const std = @import("std");
const net = @import("root.zig");
const PacketCrypto = @import("PacketCrypto.zig");
const Address = @import("Transport.zig").Address;
const Aead = std.crypto.aead.aegis.Aegis128L;
const Timestamp = std.Io.Timestamp;
const Duration = std.Io.Duration;

/// The server's answer to a client asking to connect: the connection's packet
/// keys and when the offer ends, sealed so only the server can read or change
/// them, and bound to the client's address. The server keeps nothing until
/// the client sends the token back from that address, which proves the
/// client really receives there; spoofed requests cost the server no memory.
/// The client treats the sealed token as opaque bytes.
pub const ConnectToken = @This();

/// On the issuing server's clock; the token is refused from then on.
expires_at: Timestamp,
keys: PacketCrypto.Keys,

/// How long a client has to send the token back.
pub const lifetime: Duration = .fromSeconds(10);

/// The server's secret sealing key.
pub const Key = [Aead.key_length]u8;

/// Tells sealed tokens apart; random for each one.
pub const Id = [Aead.nonce_length]u8;

pub const sealed_size: usize = @sizeOf(Id) + plaintext_size + Aead.tag_length;
pub const Sealed = [sealed_size]u8;

pub const OpenError = error{
    /// Tampered with, sealed by another server or protocol version, or sent
    /// from another address than it was issued to.
    Forged,
    Expired,
};

const timestamp_size = @divExact(@bitSizeOf(i96), 8);
const plaintext_size = timestamp_size + PacketCrypto.Keys.size;
const max_address_size = 1 + 16 + 2;

/// A fresh random sealing key. Each server process makes its own, so tokens
/// never outlive the process or meet another server's clock.
pub fn generateKey(io: std.Io) Key {
    var key: Key = undefined;
    io.random(&key);
    return key;
}

/// A token for `keys` that expires `lifetime` after `now`.
pub fn issue(now: Timestamp, keys: PacketCrypto.Keys) ConnectToken {
    return .{ .expires_at = now.addDuration(lifetime), .keys = keys };
}

/// Seals the token for the client at `client`.
pub fn seal(token: ConnectToken, io: std.Io, key: Key, client: Address) Sealed {
    var plaintext: [plaintext_size]u8 = undefined;
    defer std.crypto.secureZero(u8, &plaintext);
    std.mem.writeInt(i96, plaintext[0..timestamp_size], token.expires_at.nanoseconds, .little);
    plaintext[timestamp_size..][0..PacketCrypto.key_size].* = token.keys.client_to_server;
    plaintext[timestamp_size + PacketCrypto.key_size ..].* = token.keys.server_to_client;

    var sealed: Sealed = undefined;
    const token_id = sealed[0..@sizeOf(Id)];
    io.random(token_id);
    var address_buffer: [4 + max_address_size]u8 = undefined;
    Aead.encrypt(
        sealed[@sizeOf(Id)..][0..plaintext_size],
        sealed[@sizeOf(Id) + plaintext_size ..][0..Aead.tag_length],
        &plaintext,
        associatedData(net.protocol_version, client, &address_buffer),
        token_id.*,
        key,
    );
    return sealed;
}

/// Opens a token sent back from `client`, refusing it once `now` reaches its
/// expiry. Opening does not use it up: claim its `id` in `UsedTokens`.
pub fn open(sealed: *const Sealed, key: Key, client: Address, now: Timestamp) OpenError!ConnectToken {
    return openVersioned(net.protocol_version, sealed, key, client, now);
}

pub fn id(sealed: *const Sealed) Id {
    return sealed[0..@sizeOf(Id)].*;
}

fn openVersioned(version: u32, sealed: *const Sealed, key: Key, client: Address, now: Timestamp) OpenError!ConnectToken {
    var plaintext: [plaintext_size]u8 = undefined;
    defer std.crypto.secureZero(u8, &plaintext);
    var address_buffer: [4 + max_address_size]u8 = undefined;
    Aead.decrypt(
        &plaintext,
        sealed[@sizeOf(Id)..][0..plaintext_size],
        sealed[@sizeOf(Id) + plaintext_size ..][0..Aead.tag_length].*,
        associatedData(version, client, &address_buffer),
        id(sealed),
        key,
    ) catch return error.Forged;

    const token: ConnectToken = .{
        .expires_at = .fromNanoseconds(std.mem.readInt(i96, plaintext[0..timestamp_size], .little)),
        .keys = .{
            .client_to_server = plaintext[timestamp_size..][0..PacketCrypto.key_size].*,
            .server_to_client = plaintext[timestamp_size + PacketCrypto.key_size ..][0..PacketCrypto.key_size].*,
        },
    };
    if (now.compare(.gte, token.expires_at)) return error.Expired;
    return token;
}

/// The protocol version and the client's address, as bytes for the seal.
fn associatedData(version: u32, client: Address, buffer: *[4 + max_address_size]u8) []const u8 {
    std.mem.writeInt(u32, buffer[0..4], version, .little);
    const length: usize = switch (client) {
        .ip4 => |ip4| length: {
            buffer[4] = 4;
            buffer[5..9].* = ip4.bytes;
            std.mem.writeInt(u16, buffer[9..11], ip4.port, .big);
            break :length 11;
        },
        .ip6 => |ip6| length: {
            buffer[4] = 6;
            buffer[5..21].* = ip6.bytes;
            std.mem.writeInt(u16, buffer[21..23], ip6.port, .big);
            break :length 23;
        },
    };
    return buffer[0..length];
}

const testing = std.testing;
const UsedTokens = @import("UsedTokens.zig");
const key_exchange = @import("key_exchange.zig");

const client_address: Address = .{ .ip4 = .loopback(27015) };
const test_keys: PacketCrypto.Keys = .{
    .client_to_server = @splat(0xC5),
    .server_to_client = @splat(0x5C),
};

fn atSeconds(seconds: i64) Timestamp {
    return .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s);
}

test "a token opens with its keys before it expires, and is refused from then on" {
    const key = generateKey(testing.io);
    const sealed = issue(atSeconds(100), test_keys).seal(testing.io, key, client_address);
    const token = try open(&sealed, key, client_address, atSeconds(109));
    try testing.expectEqual(test_keys, token.keys);
    try testing.expectError(error.Expired, open(&sealed, key, client_address, atSeconds(110)));
    try testing.expectError(error.Expired, open(&sealed, key, client_address, atSeconds(1000)));
}

test "a token with any byte changed is refused" {
    const key = generateKey(testing.io);
    var sealed = issue(atSeconds(0), test_keys).seal(testing.io, key, client_address);
    for (0..sealed_size) |i| {
        sealed[i] ^= 0x80;
        try testing.expectError(error.Forged, open(&sealed, key, client_address, atSeconds(1)));
        sealed[i] ^= 0x80;
    }
    _ = try open(&sealed, key, client_address, atSeconds(1));
}

test "a token is refused from another address, by another server, or under another protocol version" {
    const key = generateKey(testing.io);
    const sealed = issue(atSeconds(0), test_keys).seal(testing.io, key, client_address);
    const other_port: Address = .{ .ip4 = .loopback(27016) };
    var other_host = client_address;
    other_host.ip4.bytes[3] = 2;
    var as_ip6: Address = .{ .ip6 = .loopback(27015) };
    as_ip6.ip6.bytes = @splat(0);
    as_ip6.ip6.bytes[10..12].* = .{ 0xFF, 0xFF };
    as_ip6.ip6.bytes[12..16].* = client_address.ip4.bytes;
    for ([_]Address{ other_port, other_host, as_ip6 }) |address| {
        try testing.expectError(error.Forged, open(&sealed, key, address, atSeconds(1)));
    }
    try testing.expectError(error.Forged, open(&sealed, generateKey(testing.io), client_address, atSeconds(1)));
    try testing.expectError(error.Forged, openVersioned(net.protocol_version + 1, &sealed, key, client_address, atSeconds(1)));
}

test "each sealed token is different, even for the same keys" {
    const key = generateKey(testing.io);
    const token = issue(atSeconds(0), test_keys);
    const first = token.seal(testing.io, key, client_address);
    const second = token.seal(testing.io, key, client_address);
    try testing.expect(!std.mem.eql(u8, &id(&first), &id(&second)));
    try testing.expect(!std.mem.eql(u8, first[@sizeOf(Id)..], second[@sizeOf(Id)..]));
}

test "a full connect: key exchange, token round trip, one claim, then packets flow both ways" {
    const io = testing.io;
    const identity: key_exchange.KeyPair = .generate(io);
    const token_key = generateKey(io);
    var used: UsedTokens = .empty;

    const client_ephemeral: key_exchange.KeyPair = .generate(io);
    const server_reply = try key_exchange.reply(io, identity, client_ephemeral.public_key, .{ .game = 1 });
    const sealed = issue(atSeconds(0), server_reply.keys).seal(io, token_key, client_address);

    const client_keys = try key_exchange.finish(client_ephemeral, identity.public_key, server_reply.ephemeral_public_key, .{ .game = 1 });
    var client: PacketCrypto = .init(client_keys, .client);
    var first_packet: [16 + PacketCrypto.overhead]u8 = undefined;
    const sealed_first = client.seal("join request....", &first_packet);

    const token = try open(&sealed, token_key, client_address, atSeconds(1));
    try used.claim(atSeconds(1), id(&sealed), token.expires_at);
    var server: PacketCrypto = .init(token.keys, .server);
    var opened: [16]u8 = undefined;
    try testing.expectEqualStrings("join request....", try server.open(sealed_first, &opened));

    var reply_buffer: [7 + PacketCrypto.overhead]u8 = undefined;
    try testing.expectEqualStrings("welcome", try client.open(server.seal("welcome", &reply_buffer), &opened));

    const replayed = try open(&sealed, token_key, client_address, atSeconds(2));
    try testing.expectError(error.Replayed, used.claim(atSeconds(2), id(&sealed), replayed.expires_at));
}
