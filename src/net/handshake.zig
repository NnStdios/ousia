//! The wire formats of a connection: the packets that set it up and the
//! sealed packets it carries.
//! Every datagram starts with a `Kind` byte, in the clear. The connect
//! request's first fields and the whole refusal keep their layout in every
//! protocol version, so any server can refuse a client on another version
//! and the client can say why.

const std = @import("std");
const net = @import("root.zig");
const PacketCrypto = @import("PacketCrypto.zig");
const ConnectToken = @import("ConnectToken.zig");
const key_exchange = @import("key_exchange.zig");
const PublicKey = key_exchange.PublicKey;
const ProtocolVersion = net.ProtocolVersion;

pub const Kind = enum(u8) {
    /// Client to server, in the clear: a `ConnectRequest`.
    connect_request = 1,
    /// Server to client, in the clear: a `ConnectReply`.
    connect_reply = 2,
    /// Server to client, in the clear: a `ConnectRefused`.
    connect_refused = 3,
    /// Either way: a `PacketCrypto` packet that opens to a `SealedKind` byte
    /// and its body.
    sealed = 4,
    /// Client to server until the server's first packet arrives: the client's
    /// `ConnectToken.Sealed`, then a `sealed` packet's body.
    sealed_with_token = 5,
    _,
};

/// The kind of a datagram, or null when it is empty.
pub fn kindOf(datagram: []const u8) ?Kind {
    if (datagram.len == 0) return null;
    return @fromBackingInt(@intCast(datagram[0]));
}

/// The first byte inside a sealed packet. It is sealed too, so nobody can
/// turn a packet into a disconnect.
pub const SealedKind = enum(u8) {
    /// A `Channel` packet follows.
    channel = 1,
    /// The sender closed the connection; nothing follows.
    disconnect = 2,
    _,
};

/// Bytes a connection adds around a channel packet: the kind, the seal, and
/// the sealed kind.
pub const sealed_overhead = 1 + PacketCrypto.overhead + 1;

/// Bytes `sealed_with_token` adds over `sealed`.
pub const token_overhead = ConnectToken.sealed_size;

/// The client's first datagram: the kind, its protocol version (`u32`,
/// little-endian), its fresh public key, then zeros up to `size`.
pub const ConnectRequest = struct {
    version: ProtocolVersion,
    client_public_key: PublicKey,

    /// Every request is padded to this, the size of the larger answer, so a
    /// request from a spoofed address never makes the server send more than
    /// it received.
    pub const size = @max(ConnectReply.size, ConnectRefused.size);

    /// The bytes every protocol version keeps in place.
    const fixed_size = 1 + 4 + key_exchange.public_key_size;

    pub fn write(request: ConnectRequest, out: *[size]u8) void {
        out.* = @splat(0);
        out[0] = @backingInt(Kind.connect_request);
        std.mem.writeInt(u32, out[1..5], request.version.toInt(), .little);
        out[5..fixed_size].* = request.client_public_key;
    }

    /// Reads a request from a client on any protocol version. Null when it is
    /// not a request or is too short to carry the version and key. A request
    /// for this version is answered only when it is at least `size` long.
    pub fn read(bytes: []const u8) ?ConnectRequest {
        if (bytes.len < fixed_size or kindOf(bytes) != .connect_request) return null;
        return .{
            .version = .fromInt(std.mem.readInt(u32, bytes[1..5], .little)),
            .client_public_key = bytes[5..fixed_size].*,
        };
    }
};

/// The server's answer to a request for its protocol version.
pub const ConnectReply = struct {
    /// The request's key, so a reply cannot be faked by someone who did not
    /// see the request.
    client_public_key: PublicKey,
    identity_public_key: PublicKey,
    ephemeral_public_key: PublicKey,
    token: ConnectToken.Sealed,

    pub const size = 1 + 3 * key_exchange.public_key_size + ConnectToken.sealed_size;

    pub fn write(reply: ConnectReply, out: *[size]u8) void {
        out[0] = @backingInt(Kind.connect_reply);
        out[1..33].* = reply.client_public_key;
        out[33..65].* = reply.identity_public_key;
        out[65..97].* = reply.ephemeral_public_key;
        out[97..].* = reply.token;
    }

    /// Null unless `bytes` is a reply of exactly `size`.
    pub fn read(bytes: []const u8) ?ConnectReply {
        if (bytes.len != size or kindOf(bytes) != .connect_reply) return null;
        return .{
            .client_public_key = bytes[1..33].*,
            .identity_public_key = bytes[33..65].*,
            .ephemeral_public_key = bytes[65..97].*,
            .token = bytes[97..size].*,
        };
    }
};

/// The server's refusal of a request, the same in every protocol version.
pub const ConnectRefused = struct {
    /// The request's key, so a refusal cannot be faked by someone who did
    /// not see the request.
    client_public_key: PublicKey,
    reason: Reason,
    server_version: ProtocolVersion,

    pub const Reason = enum(u8) {
        /// The client's protocol version is not `server_version`.
        version_mismatch = 1,
        /// Every player slot is taken.
        server_full = 2,
        _,
    };

    pub const size = 1 + key_exchange.public_key_size + 1 + 4;

    pub fn write(refused: ConnectRefused, out: *[size]u8) void {
        out[0] = @backingInt(Kind.connect_refused);
        out[1..33].* = refused.client_public_key;
        out[33] = @backingInt(refused.reason);
        std.mem.writeInt(u32, out[34..38], refused.server_version.toInt(), .little);
    }

    /// Null unless `bytes` is a refusal of exactly `size`.
    pub fn read(bytes: []const u8) ?ConnectRefused {
        if (bytes.len != size or kindOf(bytes) != .connect_refused) return null;
        return .{
            .client_public_key = bytes[1..33].*,
            .reason = @fromBackingInt(@intCast(bytes[33])),
            .server_version = .fromInt(std.mem.readInt(u32, bytes[34..38], .little)),
        };
    }
};

const testing = std.testing;

fn testKey(byte: u8) PublicKey {
    return @splat(byte);
}

test "connect packets survive writing and reading, and wrong sizes or kinds are refused" {
    var request_bytes: [ConnectRequest.size]u8 = undefined;
    ConnectRequest.write(.{ .version = .{ .game = 7 }, .client_public_key = testKey(1) }, &request_bytes);
    const request = ConnectRequest.read(&request_bytes).?;
    try testing.expectEqual(ProtocolVersion{ .game = 7 }, request.version);
    try testing.expectEqual(testKey(1), request.client_public_key);
    try testing.expectEqual(null, ConnectRequest.read(request_bytes[0 .. ConnectRequest.fixed_size - 1]));

    const reply: ConnectReply = .{
        .client_public_key = testKey(1),
        .identity_public_key = testKey(2),
        .ephemeral_public_key = testKey(3),
        .token = @splat(4),
    };
    var reply_bytes: [ConnectReply.size]u8 = undefined;
    reply.write(&reply_bytes);
    try testing.expectEqual(reply, ConnectReply.read(&reply_bytes).?);
    try testing.expectEqual(null, ConnectReply.read(reply_bytes[0 .. ConnectReply.size - 1]));
    try testing.expectEqual(null, ConnectRequest.read(&reply_bytes));

    const refused: ConnectRefused = .{ .client_public_key = testKey(1), .reason = .version_mismatch, .server_version = .{ .engine = 77, .game = 8 } };
    var refused_bytes: [ConnectRefused.size]u8 = undefined;
    refused.write(&refused_bytes);
    try testing.expectEqual(refused, ConnectRefused.read(&refused_bytes).?);
    try testing.expectEqual(null, ConnectReply.read(&refused_bytes));
}

test "a request from another protocol version still reads its version and key" {
    var bytes: [ConnectRequest.fixed_size]u8 = undefined;
    bytes[0] = @backingInt(Kind.connect_request);
    std.mem.writeInt(u32, bytes[1..5], 999, .little);
    bytes[5..].* = testKey(9);
    const request = ConnectRequest.read(&bytes).?;
    try testing.expectEqual(999, request.version.toInt());
    try testing.expectEqual(testKey(9), request.client_public_key);
}
