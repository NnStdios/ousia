const std = @import("std");
const Transport = @import("Transport.zig");
const Address = Transport.Address;
const Channel = @import("Channel.zig");
const ReliableQueue = @import("ReliableQueue.zig");
const PacketCrypto = @import("PacketCrypto.zig");
const ConnectToken = @import("ConnectToken.zig");
const handshake = @import("handshake.zig");
const Timestamp = std.Io.Timestamp;
const Duration = std.Io.Duration;

/// An open, encrypted connection with one peer, the part the client and the
/// server share. Each packet carries the `ReliableQueue` block, then
/// unreliable bytes, inside a `Channel` packet sealed with `PacketCrypto`.
/// Packets that fail to open are dropped. Keeps sending while idle, times
/// out when the peer goes silent, and closes on a disconnect from either
/// side. The caller receives from the transport and passes this peer's
/// sealed packets to `receive`. Free with `deinit`. Not thread-safe.
pub const Connection = @This();

transport: Transport,
remote: Address,
crypto: PacketCrypto,
channel: Channel = .empty,
reliable: ReliableQueue,
params: Params,
/// Sent in front of every packet until the peer's first packet arrives, so
/// the server can accept the connection from whichever packet reaches it.
token: ?ConnectToken.Sealed = null,
last_received_at: Timestamp,
/// Null until the first packet goes out, so the first `update` sends.
last_sent_at: ?Timestamp = null,
/// Null while open.
closed: ?CloseReason = null,
/// The last packet opened; `Received.unreliable` points into it.
opened: [Transport.max_packet_size]u8 = undefined,

pub const Params = struct {
    /// Longest silence from the peer before the connection times out.
    timeout: Duration = .fromSeconds(10),
    /// Longest gap between sent packets: an empty one goes out when nothing
    /// else did, so acks and the round trip stay fresh while idle. At most
    /// `ReliableQueue.resend_delay_min` on both sides, or reliable data is
    /// resent before its ack can arrive.
    send_interval_max: Duration = .fromMilliseconds(15),
    /// Copies of the disconnect packet sent, since any of them may be lost.
    disconnect_copies: u8 = 4,
};

pub const CloseReason = enum {
    /// Nothing arrived from the peer for `Params.timeout`.
    timed_out,
    /// The peer sent a disconnect.
    disconnected_by_peer,
    /// This side called `disconnect`.
    disconnected,
    /// The peer broke the protocol inside an authenticated packet.
    malformed,
};

/// A packet `receive` accepted.
pub const Received = struct {
    /// The bytes after the reliable block; valid until the next `receive`.
    unreliable: []const u8,
};

pub const SendError = Transport.SendError || error{Closed};

/// Starts the connection as open at `now`, with nothing received yet.
pub fn init(
    gpa: std.mem.Allocator,
    transport: Transport,
    remote: Address,
    keys: PacketCrypto.Keys,
    side: PacketCrypto.Side,
    now: Timestamp,
    params: Params,
) error{OutOfMemory}!Connection {
    return .{
        .transport = transport,
        .remote = remote,
        .crypto = .init(keys, side),
        .reliable = try .init(gpa),
        .params = params,
        .last_received_at = now,
    };
}

pub fn deinit(connection: *Connection) void {
    connection.reliable.deinit();
}

/// Queues `message` to be sent reliably; it goes out with the next packets.
pub fn enqueue(connection: *Connection, message: []const u8) error{ OutOfMemory, MessageTooLarge }!void {
    return connection.reliable.enqueue(message);
}

/// The next reliable message from the peer, in send order. Valid until the
/// next `receive`.
pub fn nextMessage(connection: *Connection) ?[]const u8 {
    return connection.reliable.next();
}

/// Largest `unreliable` that `send` takes now, bytes. Smaller while the
/// token rides along.
pub fn unreliableSizeMax(connection: *const Connection) usize {
    const token_size: usize = if (connection.token != null) handshake.token_overhead else 0;
    return unreliable_size_max - token_size;
}

/// Largest `unreliable` that `send` takes once the peer has answered and the
/// token no longer rides along, bytes.
pub const unreliable_size_max = Channel.max_payload_size - empty_block_size;

const empty_block_size = 1;

/// Sends a packet with the reliable data due at `now`, then `unreliable`.
pub fn send(connection: *Connection, now: Timestamp, unreliable: []const u8) SendError!void {
    if (connection.closed != null) return error.Closed;
    if (unreliable.len > connection.unreliableSizeMax()) return error.PacketTooLarge;
    var payload: [Channel.max_payload_size]u8 = undefined;
    const block_room = connection.unreliableSizeMax() + empty_block_size - unreliable.len;
    const block_len = connection.reliable.write(now, connection.channel.rtt, payload[0..block_room]);
    @memcpy(payload[block_len..][0..unreliable.len], unreliable);

    var plaintext: [1 + Channel.max_packet_size]u8 = undefined;
    plaintext[0] = @backingInt(handshake.SealedKind.channel);
    const packet = connection.channel.write(now, payload[0 .. block_len + unreliable.len], plaintext[1..]) catch
        unreachable; // The payload was sized to fit above.
    connection.reliable.packetSent(packet.sequence);
    try connection.transmit(now, plaintext[0 .. 1 + packet.bytes.len]);
}

fn transmit(connection: *Connection, now: Timestamp, plaintext: []const u8) Transport.SendError!void {
    var datagram: [Transport.max_packet_size]u8 = undefined;
    var len: usize = 1;
    if (connection.token) |token| {
        datagram[0] = @backingInt(handshake.Kind.sealed_with_token);
        datagram[1..][0..handshake.token_overhead].* = token;
        len += handshake.token_overhead;
    } else {
        datagram[0] = @backingInt(handshake.Kind.sealed);
    }
    len += connection.crypto.seal(plaintext, datagram[len..]).len;
    connection.last_sent_at = now;
    connection.transport.send(connection.remote, datagram[0..len]) catch |err| switch (err) {
        error.PacketDropped => {},
        else => return err,
    };
}

/// Call every tick or frame: closes the connection once the peer has been
/// silent for `Params.timeout`, and otherwise sends an empty packet when
/// nothing went out yet or for `Params.send_interval_max`.
pub fn update(connection: *Connection, now: Timestamp) SendError!void {
    if (connection.closed != null) return;
    if (connection.last_received_at.durationTo(now).nanoseconds >= connection.params.timeout.nanoseconds) {
        connection.closed = .timed_out;
        return;
    }
    const last_sent_at = connection.last_sent_at orelse return connection.send(now, "");
    if (last_sent_at.durationTo(now).nanoseconds >= connection.params.send_interval_max.nanoseconds) {
        try connection.send(now, "");
    }
}

/// Takes in a sealed packet from the peer that arrived at `now`: the bytes
/// after the kind and any token. Returns null for a packet that fails to
/// open, a duplicate, a disconnect, or one that closes the connection as
/// malformed; read `closed` to tell. Messages it completes are handed out by
/// `nextMessage`.
pub fn receive(connection: *Connection, now: Timestamp, sealed: []const u8) error{OutOfMemory}!?Received {
    if (connection.closed != null) return null;
    const plaintext = connection.crypto.open(sealed, &connection.opened) catch return null;
    connection.last_received_at = now;
    connection.token = null;
    if (plaintext.len == 0) return connection.close(.malformed);
    switch (@as(handshake.SealedKind, @fromBackingInt(@intCast(plaintext[0])))) {
        .channel => {},
        .disconnect => return connection.close(.disconnected_by_peer),
        _ => return connection.close(.malformed),
    }

    const received = connection.channel.receive(now, plaintext[1..]) orelse return null;
    connection.reliable.onAcked(received.newly_acked);
    const block_len = connection.reliable.read(received.payload) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed, error.MessageTooLarge => return connection.close(.malformed),
    };
    return .{ .unreliable = received.payload[block_len..] };
}

fn close(connection: *Connection, reason: CloseReason) ?Received {
    connection.closed = reason;
    return null;
}

/// Closes the connection and tells the peer, sending the disconnect
/// `Params.disconnect_copies` times. Nothing is sent or received after.
pub fn disconnect(connection: *Connection, now: Timestamp) Transport.SendError!void {
    if (connection.closed != null) return;
    connection.closed = .disconnected;
    const plaintext = [_]u8{@backingInt(handshake.SealedKind.disconnect)};
    for (0..connection.params.disconnect_copies) |_| try connection.transmit(now, &plaintext);
}

/// The sealed part of a `sealed` or `sealed_with_token` datagram, or null
/// for any other kind or one too short.
pub fn sealedPart(datagram: []const u8) ?[]const u8 {
    return switch (handshake.kindOf(datagram) orelse return null) {
        .sealed => datagram[1..],
        .sealed_with_token => if (datagram.len > 1 + handshake.token_overhead) datagram[1 + handshake.token_overhead ..] else null,
        else => null,
    };
}

const testing = std.testing;
const LoopbackTransport = @import("LoopbackTransport.zig");
const LossyTransport = @import("LossyTransport.zig");
const atMilliseconds = @import("TestLink.zig").atMilliseconds;

const test_keys: PacketCrypto.Keys = .{
    .client_to_server = @splat(0x31),
    .server_to_client = @splat(0x13),
};

/// Two connections over loopback, each sending through its own lossy wrapper.
const TestPair = struct {
    network: LoopbackTransport,
    ends: [2]*LoopbackTransport.Endpoint,
    lossy: [2]LossyTransport,
    connections: [2]Connection,
    /// Unreliable bytes each side accepted, in arrival order.
    unreliable: [2]std.ArrayList(u8) = @splat(.empty),
    buffer: [Transport.max_packet_size]u8 = undefined,

    fn init(pair: *TestPair, options: LossyTransport.Options, params: Params) !void {
        pair.* = .{ .network = .init(testing.allocator), .ends = undefined, .lossy = undefined, .connections = undefined };
        for (&pair.ends) |*end| end.* = try pair.network.open();
        for (&pair.lossy, pair.ends, 0..) |*lossy, end, side| {
            var side_options = options;
            side_options.seed +%= side;
            lossy.* = try .init(testing.allocator, end.transport(), side_options);
        }
        const sides = [2]PacketCrypto.Side{ .client, .server };
        for (&pair.connections, sides, 0..) |*connection, side, index| {
            connection.* = try .init(testing.allocator, pair.lossy[index].transport(), pair.ends[1 - index].address, test_keys, side, .zero, params);
        }
    }

    fn deinit(pair: *TestPair) void {
        for (&pair.connections) |*connection| connection.deinit();
        for (&pair.unreliable) |*bytes| bytes.deinit(testing.allocator);
        for (&pair.lossy) |*lossy| lossy.deinit();
        pair.network.deinit();
    }

    /// Delivers what is due at `now` to both sides and updates them.
    fn step(pair: *TestPair, now: Timestamp) !void {
        for (&pair.lossy) |*lossy| lossy.update(now);
        for (pair.ends, &pair.connections, &pair.unreliable) |end, *connection, *bytes| {
            while (try end.transport().receive(&pair.buffer)) |datagram| {
                const sealed = sealedPart(datagram.data) orelse continue;
                if (try connection.receive(now, sealed)) |received| try bytes.appendSlice(testing.allocator, received.unreliable);
            }
            try connection.update(now);
        }
    }
};

test "reliable messages and unreliable bytes flow both ways under loss" {
    var pair: TestPair = undefined;
    try pair.init(.{ .loss_chance = 0.3, .duplicate_chance = 0.1, .latency = .fromMilliseconds(20), .jitter = .fromMilliseconds(10), .seed = 3 }, .{});
    defer pair.deinit();
    try pair.connections[0].enqueue("hello server");
    try pair.connections[1].enqueue("hello client");

    var messages: [2]u32 = @splat(0);
    var now_ms: i64 = 0;
    while (now_ms < 2000) : (now_ms += 8) {
        const now = atMilliseconds(now_ms);
        try pair.step(now);
        for (&pair.connections, &messages, [2][]const u8{ "hello client", "hello server" }) |*connection, *count, expected| {
            while (connection.nextMessage()) |message| {
                try testing.expectEqualStrings(expected, message);
                count.* += 1;
            }
        }
        if (now_ms < 1000) for (&pair.connections) |*connection| try connection.send(now, "u");
    }

    try testing.expectEqual([2]u32{ 1, 1 }, messages);
    for (pair.unreliable) |bytes| try testing.expect(bytes.items.len > 50 and bytes.items.len < 125);
    for (pair.connections) |connection| try testing.expectEqual(null, connection.closed);
}

test "a packet changed on the way is dropped without closing the connection" {
    var pair: TestPair = undefined;
    try pair.init(.{}, .{});
    defer pair.deinit();
    try pair.connections[0].send(.zero, "intact");
    pair.lossy[0].update(.zero);
    const datagram = (try pair.ends[1].transport().receive(&pair.buffer)).?;
    datagram.data[datagram.data.len - 1] ^= 1;
    try testing.expectEqual(null, try pair.connections[1].receive(.zero, sealedPart(datagram.data).?));
    datagram.data[datagram.data.len - 1] ^= 1;
    const received = (try pair.connections[1].receive(.zero, sealedPart(datagram.data).?)).?;
    try testing.expectEqualStrings("intact", received.unreliable);
    try testing.expectEqual(null, pair.connections[1].closed);
}

test "an idle connection keeps sending, so neither side times out" {
    var pair: TestPair = undefined;
    try pair.init(.{ .loss_chance = 0.5, .latency = .fromMilliseconds(50), .seed = 5 }, .{ .timeout = .fromMilliseconds(500) });
    defer pair.deinit();
    var now_ms: i64 = 0;
    while (now_ms < 5000) : (now_ms += 1) try pair.step(atMilliseconds(now_ms));
    for (pair.connections) |connection| {
        try testing.expectEqual(null, connection.closed);
        try testing.expect(connection.channel.rtt.sample_count > 50);
    }
}

test "a connection times out once the peer is silent for the timeout, and not before, and then the peer times out too" {
    var pair: TestPair = undefined;
    try pair.init(.{}, .{ .timeout = .fromMilliseconds(500) });
    defer pair.deinit();
    var now_ms: i64 = 0;
    while (now_ms <= 100) : (now_ms += 1) try pair.step(atMilliseconds(now_ms));
    const last_heard = pair.connections[0].last_received_at;

    pair.lossy[1].options.loss_chance = 1;
    while (now_ms < 2000) : (now_ms += 1) {
        const now = atMilliseconds(now_ms);
        try pair.step(now);
        const timed_out = last_heard.durationTo(now).nanoseconds >= pair.connections[0].params.timeout.nanoseconds;
        try testing.expectEqual(timed_out, pair.connections[0].closed == .timed_out);
    }
    try testing.expectEqual(.timed_out, pair.connections[1].closed);
}

test "a disconnect reaches the peer under loss, and nothing is sent or accepted after it" {
    var pair: TestPair = undefined;
    try pair.init(.{ .loss_chance = 0.5, .seed = 9 }, .{});
    defer pair.deinit();
    try pair.step(.zero);
    try pair.connections[0].disconnect(atMilliseconds(1));
    try testing.expectEqual(.disconnected, pair.connections[0].closed);
    try testing.expectError(error.Closed, pair.connections[0].send(atMilliseconds(1), ""));

    var now_ms: i64 = 1;
    while (now_ms < 100) : (now_ms += 1) try pair.step(atMilliseconds(now_ms));
    try testing.expectEqual(.disconnected_by_peer, pair.connections[1].closed);
    try testing.expectEqual(.disconnected, pair.connections[0].closed);
}

test "the token rides in front of packets until the peer answers, and packets still fit" {
    var pair: TestPair = undefined;
    try pair.init(.{}, .{});
    defer pair.deinit();
    pair.connections[0].token = @splat(0x77);
    const largest: [Channel.max_payload_size - handshake.token_overhead - 1]u8 = @splat(1);
    try testing.expectEqual(largest.len, pair.connections[0].unreliableSizeMax());
    try testing.expectError(error.PacketTooLarge, pair.connections[0].send(.zero, largest[0..] ++ "!"));
    try pair.connections[0].send(.zero, &largest);
    pair.lossy[0].update(.zero);

    const datagram = (try pair.ends[1].transport().receive(&pair.buffer)).?;
    try testing.expectEqual(Transport.max_packet_size, datagram.data.len);
    try testing.expectEqual(.sealed_with_token, handshake.kindOf(datagram.data));
    try testing.expectEqualSlices(u8, &largest, (try pair.connections[1].receive(.zero, sealedPart(datagram.data).?)).?.unreliable);

    try pair.connections[1].send(.zero, "");
    pair.lossy[1].update(.zero);
    const reply = (try pair.ends[0].transport().receive(&pair.buffer)).?;
    _ = try pair.connections[0].receive(.zero, sealedPart(reply.data).?);
    try testing.expectEqual(null, pair.connections[0].token);
}
