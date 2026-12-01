const std = @import("std");
const ProtocolVersion = @import("ProtocolVersion.zig").ProtocolVersion;
const Transport = @import("Transport.zig");
const Address = Transport.Address;
const PacketCrypto = @import("PacketCrypto.zig");
const ConnectToken = @import("ConnectToken.zig");
const UsedTokens = @import("UsedTokens.zig");
const key_exchange = @import("key_exchange.zig");
const handshake = @import("handshake.zig");
const Timestamp = std.Io.Timestamp;

/// The server's front door. Answers connect requests with a sealed token, or
/// refuses ones from another protocol version or while `full`, keeping no
/// state for any. Accepts a connection when its token comes back unused from
/// the address it was issued to. Answers at most
/// `Params.connect_requests_per_second_max` requests. Allocates nothing. Not
/// thread-safe.
pub const Listener = @This();

transport: Transport,
identity: key_exchange.KeyPair,
version: ProtocolVersion,
token_key: ConnectToken.Key,
used_tokens: UsedTokens = .empty,
params: Params,
/// Set while every player slot is taken: requests are refused, and tokens
/// issued before are ignored, so their clients time out.
full: bool = false,
/// Time the rate cap has banked for answers, at most one second; each answer
/// spends one second divided by the rate.
answer_budget_ns: i96,
budget_updated_at: Timestamp,

pub const Params = struct {
    /// Most connect requests answered per second, from all addresses at once.
    /// Each costs two X25519 operations, and a request's source address can
    /// be spoofed, so a cap per address would not hold.
    connect_requests_per_second_max: u32 = 128,
};

/// A connection to create, from a datagram with a valid, unused token.
pub const Accepted = struct {
    address: Address,
    keys: PacketCrypto.Keys,
    token_id: ConnectToken.Id,
};

/// Makes a fresh token key, so tokens never outlive this listener. Clients
/// on another `version` are refused.
pub fn init(io: std.Io, transport: Transport, identity: key_exchange.KeyPair, version: ProtocolVersion, now: Timestamp, params: Params) Listener {
    return .{
        .transport = transport,
        .identity = identity,
        .version = version,
        .token_key = ConnectToken.generateKey(io),
        .params = params,
        .answer_budget_ns = std.time.ns_per_s,
        .budget_updated_at = now,
    };
}

/// Takes in a datagram from an address with no connection, or one its
/// `ServerConnection` does not own. Answers connect requests and returns the
/// connection to create when the datagram carries a valid, unused token;
/// pass the datagram on to the new connection's `receive`. Ignores the rest.
pub fn receive(listener: *Listener, io: std.Io, now: Timestamp, datagram: Transport.Datagram) Transport.SendError!?Accepted {
    switch (handshake.kindOf(datagram.data) orelse return null) {
        .connect_request => try listener.answer(io, now, datagram.from, datagram.data),
        .sealed_with_token => return listener.accept(now, datagram),
        else => {},
    }
    return null;
}

fn answer(listener: *Listener, io: std.Io, now: Timestamp, from: Address, bytes: []const u8) Transport.SendError!void {
    const request = handshake.ConnectRequest.read(bytes) orelse return;
    if (request.version != listener.version) return listener.refuse(now, from, bytes, request, .version_mismatch);
    if (bytes.len < handshake.ConnectRequest.size) return;
    if (listener.full) return listener.refuse(now, from, bytes, request, .server_full);
    if (!listener.spendAnswer(now)) return;

    var server_reply = key_exchange.reply(io, listener.identity, request.client_public_key, listener.version) catch |err| switch (err) {
        error.WeakPublicKey => return,
    };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&server_reply.keys));
    var reply: [handshake.ConnectReply.size]u8 = undefined;
    handshake.ConnectReply.write(.{
        .client_public_key = request.client_public_key,
        .identity_public_key = listener.identity.public_key,
        .ephemeral_public_key = server_reply.ephemeral_public_key,
        .token = ConnectToken.issue(now, server_reply.keys).seal(io, listener.token_key, from),
    }, &reply);
    return send(listener.transport, from, &reply);
}

fn refuse(
    listener: *Listener,
    now: Timestamp,
    from: Address,
    bytes: []const u8,
    request: handshake.ConnectRequest,
    reason: handshake.ConnectRefused.Reason,
) Transport.SendError!void {
    if (bytes.len < handshake.ConnectRefused.size or !listener.spendAnswer(now)) return;
    var refused: [handshake.ConnectRefused.size]u8 = undefined;
    handshake.ConnectRefused.write(.{
        .client_public_key = request.client_public_key,
        .reason = reason,
        .server_version = listener.version,
    }, &refused);
    return send(listener.transport, from, &refused);
}

fn send(transport: Transport, to: Address, bytes: []const u8) Transport.SendError!void {
    transport.send(to, bytes) catch |err| switch (err) {
        error.PacketDropped => {},
        else => return err,
    };
}

/// Whether the rate cap allows one more answer at `now`, spending it if so.
fn spendAnswer(listener: *Listener, now: Timestamp) bool {
    const rate = listener.params.connect_requests_per_second_max;
    if (rate == 0) return false;
    const elapsed = @max(listener.budget_updated_at.durationTo(now).nanoseconds, 0);
    listener.answer_budget_ns = @min(listener.answer_budget_ns + elapsed, std.time.ns_per_s);
    listener.budget_updated_at = now;
    const cost: i96 = std.time.ns_per_s / rate;
    if (listener.answer_budget_ns < cost) return false;
    listener.answer_budget_ns -= cost;
    return true;
}

fn accept(listener: *Listener, now: Timestamp, datagram: Transport.Datagram) ?Accepted {
    if (listener.full or datagram.data.len < 1 + handshake.token_overhead) return null;
    const sealed = datagram.data[1..][0..ConnectToken.sealed_size];
    const token = ConnectToken.open(sealed, listener.token_key, datagram.from, now) catch return null;
    const token_id = ConnectToken.id(sealed);
    listener.used_tokens.claim(now, token_id, token.expires_at) catch return null;
    return .{ .address = datagram.from, .keys = token.keys, .token_id = token_id };
}

const testing = std.testing;
const LoopbackTransport = @import("LoopbackTransport.zig");
const atMilliseconds = @import("TestLink.zig").atMilliseconds;

const TestFront = struct {
    network: LoopbackTransport,
    server_end: *LoopbackTransport.Endpoint,
    client_end: *LoopbackTransport.Endpoint,
    listener: Listener,
    buffer: [Transport.max_packet_size]u8 = undefined,

    fn init(front: *TestFront, params: Params) !void {
        front.network = .init(testing.allocator);
        front.server_end = try front.network.open();
        front.client_end = try front.network.open();
        front.listener = .init(testing.io, front.server_end.transport(), .generate(testing.io), test_version, .zero, params);
    }

    fn deinit(front: *TestFront) void {
        front.network.deinit();
    }

    /// Sends `bytes` from the client end and lets the listener take them in.
    fn request(front: *TestFront, now: Timestamp, bytes: []const u8) !?Accepted {
        try front.client_end.transport().send(front.server_end.address, bytes);
        const datagram = (try front.server_end.transport().receive(&front.buffer)).?;
        return front.listener.receive(testing.io, now, datagram);
    }

    fn answerCount(front: *TestFront) !usize {
        var count: usize = 0;
        while (try front.client_end.transport().receive(&front.buffer)) |_| count += 1;
        return count;
    }
};

const test_version: ProtocolVersion = .{ .game = 3 };

fn testRequest(version: ProtocolVersion) [handshake.ConnectRequest.size]u8 {
    var bytes: [handshake.ConnectRequest.size]u8 = undefined;
    handshake.ConnectRequest.write(.{ .version = version, .client_public_key = key_exchange.KeyPair.generate(testing.io).public_key }, &bytes);
    return bytes;
}

test "a request is answered with a reply, another version is refused, and short requests get nothing" {
    var front: TestFront = undefined;
    try front.init(.{});
    defer front.deinit();

    const request = testRequest(test_version);
    _ = try front.request(.zero, &request);
    const reply = handshake.ConnectReply.read((try front.client_end.transport().receive(&front.buffer)).?.data).?;
    try testing.expectEqual(front.listener.identity.public_key, reply.identity_public_key);
    try testing.expectEqualSlices(u8, request[5..37], &reply.client_public_key);

    const old = testRequest(.{ .game = test_version.game + 1 });
    _ = try front.request(.zero, old[0..handshake.ConnectRefused.size]);
    const refused = handshake.ConnectRefused.read((try front.client_end.transport().receive(&front.buffer)).?.data).?;
    try testing.expectEqual(.version_mismatch, refused.reason);
    try testing.expectEqual(test_version, refused.server_version);

    _ = try front.request(.zero, request[0 .. handshake.ConnectRequest.size - 1]);
    _ = try front.request(.zero, old[0 .. handshake.ConnectRefused.size - 1]);
    try testing.expectEqual(0, try front.answerCount());
}

test "requests past the rate cap go unanswered until the budget refills" {
    var front: TestFront = undefined;
    try front.init(.{ .connect_requests_per_second_max = 100 });
    defer front.deinit();
    const request = testRequest(test_version);

    var answered: usize = 0;
    for (0..150) |_| {
        _ = try front.request(.zero, &request);
        answered += try front.answerCount();
    }
    try testing.expectEqual(100, answered);

    answered = 0;
    for (0..100) |_| {
        _ = try front.request(atMilliseconds(500), &request);
        answered += try front.answerCount();
    }
    try testing.expectEqual(50, answered);
}

test "a token comes back as one accepted connection, only from its address and only once" {
    var front: TestFront = undefined;
    try front.init(.{});
    defer front.deinit();
    _ = try front.request(.zero, &testRequest(test_version));
    const reply = handshake.ConnectReply.read((try front.client_end.transport().receive(&front.buffer)).?.data).?;

    var first_packet: [1 + handshake.token_overhead + 8]u8 = @splat(0);
    first_packet[0] = @backingInt(handshake.Kind.sealed_with_token);
    first_packet[1..][0..handshake.token_overhead].* = reply.token;

    const elsewhere = try front.network.open();
    try elsewhere.transport().send(front.server_end.address, &first_packet);
    const from_elsewhere = (try front.server_end.transport().receive(&front.buffer)).?;
    try testing.expectEqual(null, try front.listener.receive(testing.io, .zero, from_elsewhere));

    const accepted = (try front.request(atMilliseconds(1), &first_packet)).?;
    try testing.expect(accepted.address.eql(&front.client_end.address));
    try testing.expectEqual(ConnectToken.id(&reply.token), accepted.token_id);
    try testing.expectEqual(null, try front.request(atMilliseconds(2), &first_packet));
}

test "while full, requests are refused as full and tokens issued before are ignored" {
    var front: TestFront = undefined;
    try front.init(.{});
    defer front.deinit();
    _ = try front.request(.zero, &testRequest(test_version));
    const reply = handshake.ConnectReply.read((try front.client_end.transport().receive(&front.buffer)).?.data).?;

    front.listener.full = true;
    _ = try front.request(.zero, &testRequest(test_version));
    const refused = handshake.ConnectRefused.read((try front.client_end.transport().receive(&front.buffer)).?.data).?;
    try testing.expectEqual(.server_full, refused.reason);

    var first_packet: [1 + handshake.token_overhead + 8]u8 = @splat(0);
    first_packet[0] = @backingInt(handshake.Kind.sealed_with_token);
    first_packet[1..][0..handshake.token_overhead].* = reply.token;
    try testing.expectEqual(null, try front.request(atMilliseconds(1), &first_packet));
    front.listener.full = false;
    try testing.expect(try front.request(atMilliseconds(2), &first_packet) != null);
}
