const std = @import("std");
const Transport = @import("Transport.zig");
const RoundTripTime = @import("RoundTripTime.zig");
const sequence = @import("sequence.zig");
const handshake = @import("handshake.zig");
const Timestamp = std.Io.Timestamp;
const Duration = std.Io.Duration;

/// One side of an unreliable packet stream with a single peer: numbers each
/// packet it sends, tells the peer which of its packets arrived, learns which
/// of its own arrived, measures the round trip, and drops duplicate and
/// too-old packets. It never resends and never touches the network: the
/// caller transmits what `write` builds, and passes each packet from this
/// peer to `receive`, so it can seal packets and one socket can serve many
/// channels. Allocates nothing. Not thread-safe.
pub const Channel = @This();

next_sequence: u16 = 0,
sent: sequence.SequenceBuffer(SentPacket, window) = .empty,
received: sequence.SequenceBuffer(void, window) = .empty,
/// When the newest packet in `received` arrived, to report the ack delay.
newest_received_at: Timestamp = .zero,
rtt: RoundTripTime = .empty,
newly_acked: [ack_count]u16 = undefined,
newly_acked_len: usize = 0,

/// Packets remembered in each direction: a packet arriving this far behind
/// the newest is dropped as too old. Two seconds at 128 Hz.
pub const window = 256;

/// Packets each packet acks: the newest received and the 32 before it.
pub const ack_count = 33;

/// Largest payload `write` takes, bytes; room is left for the header and for
/// a connection to frame and seal the packet.
pub const max_payload_size = max_packet_size - Header.size;

/// Largest packet `write` builds, bytes.
pub const max_packet_size = Transport.max_packet_size - handshake.sealed_overhead;

pub const empty: Channel = .{};

/// The wire header in front of every payload, little-endian.
pub const Header = struct {
    sequence: u16,
    /// The newest sequence received from the peer; ignored unless `has_acks`.
    ack: u16,
    /// Bit `i` set: sequence `ack - 1 - i` was received too.
    ack_bits: u32,
    /// How long the sender held `ack` before sending this, in `ack_delay_unit`s.
    ack_delay: u16,
    /// False until the sender has received anything.
    has_acks: bool,

    pub const size = 11;

    /// Ack delay resolution: 8 microseconds, so the field reaches about half a second.
    pub const ack_delay_unit_ns = 8 * std.time.ns_per_us;

    const flag_has_acks: u8 = 1;

    pub fn write(header: Header, out: *[size]u8) void {
        std.mem.writeInt(u16, out[0..2], header.sequence, .little);
        std.mem.writeInt(u16, out[2..4], header.ack, .little);
        std.mem.writeInt(u32, out[4..8], header.ack_bits, .little);
        std.mem.writeInt(u16, out[8..10], header.ack_delay, .little);
        out[10] = if (header.has_acks) flag_has_acks else 0;
    }

    /// Null when `bytes` is too short or sets flags this version does not know.
    pub fn read(bytes: []const u8) ?Header {
        if (bytes.len < size) return null;
        const flags = bytes[10];
        if (flags & ~flag_has_acks != 0) return null;
        return .{
            .sequence = std.mem.readInt(u16, bytes[0..2], .little),
            .ack = std.mem.readInt(u16, bytes[2..4], .little),
            .ack_bits = std.mem.readInt(u32, bytes[4..8], .little),
            .ack_delay = std.mem.readInt(u16, bytes[8..10], .little),
            .has_acks = flags & flag_has_acks != 0,
        };
    }
};

const SentPacket = struct {
    sent_at: Timestamp,
    acked: bool,
};

/// A packet `receive` accepted.
pub const Received = struct {
    sequence: u16,
    /// Points into the bytes passed to `receive`.
    payload: []const u8,
    /// Sequences of our packets this one acked for the first time, oldest
    /// first; valid until the next `receive`.
    newly_acked: []const u16,
};

/// A packet `write` built.
pub const Packet = struct {
    /// Remember what went in the packet by this, to match `newly_acked`.
    sequence: u16,
    /// Points into the buffer passed to `write`.
    bytes: []u8,
};

/// Builds the next packet to the peer around `payload` into `out`, counting
/// it as sent at `now`; transmit it right away. An empty payload carries only
/// acks. A packet lost on the way still uses its sequence, as any loss would.
pub fn write(channel: *Channel, now: Timestamp, payload: []const u8, out: *[max_packet_size]u8) error{PacketTooLarge}!Packet {
    if (payload.len > max_payload_size) return error.PacketTooLarge;
    const packet_sequence = channel.next_sequence;
    channel.nextHeader(now, packet_sequence).write(out[0..Header.size]);
    @memcpy(out[Header.size..][0..payload.len], payload);

    channel.sent.insert(packet_sequence).?.* = .{ .sent_at = now, .acked = false };
    channel.next_sequence +%= 1;
    return .{ .sequence = packet_sequence, .bytes = out[0 .. Header.size + payload.len] };
}

fn nextHeader(channel: *Channel, now: Timestamp, packet_sequence: u16) Header {
    const newest = channel.received.newest orelse
        return .{ .sequence = packet_sequence, .ack = 0, .ack_bits = 0, .ack_delay = 0, .has_acks = false };
    var ack_bits: u32 = 0;
    for (0..ack_count - 1) |i| {
        if (channel.received.contains(newest -% 1 -% @as(u16, @intCast(i)))) ack_bits |= @as(u32, 1) << @intCast(i);
    }
    const held_ns = channel.newest_received_at.durationTo(now).nanoseconds;
    const delay_units = @divTrunc(@max(held_ns, 0), Header.ack_delay_unit_ns);
    return .{
        .sequence = packet_sequence,
        .ack = newest,
        .ack_bits = ack_bits,
        .ack_delay = std.math.lossyCast(u16, delay_units),
        .has_acks = true,
    };
}

/// Takes in a datagram from the peer that arrived at `now`. Returns null,
/// changing nothing, for a malformed packet, a duplicate, or one `window` or
/// more behind the newest. A late packet inside the window is accepted once.
pub fn receive(channel: *Channel, now: Timestamp, bytes: []const u8) ?Received {
    const packet_header = Header.read(bytes) orelse return null;
    if (channel.received.contains(packet_header.sequence)) return null;
    _ = channel.received.insert(packet_header.sequence) orelse return null;
    if (channel.received.newest == packet_header.sequence) channel.newest_received_at = now;

    channel.newly_acked_len = 0;
    if (packet_header.has_acks) channel.processAcks(now, packet_header);
    return .{
        .sequence = packet_header.sequence,
        .payload = bytes[Header.size..],
        .newly_acked = channel.newly_acked[0..channel.newly_acked_len],
    };
}

fn processAcks(channel: *Channel, now: Timestamp, packet_header: Header) void {
    var i: usize = ack_count;
    while (i > 0) {
        i -= 1;
        const acked = i == 0 or packet_header.ack_bits & (@as(u32, 1) << @intCast(i - 1)) != 0;
        if (!acked) continue;
        const acked_sequence = packet_header.ack -% @as(u16, @intCast(i));
        const sent = channel.sent.get(acked_sequence) orelse continue;
        if (sent.acked) continue;
        sent.acked = true;
        channel.newly_acked[channel.newly_acked_len] = acked_sequence;
        channel.newly_acked_len += 1;
        if (i == 0) {
            const ack_delay: Duration = .{ .nanoseconds = @as(i96, packet_header.ack_delay) * Header.ack_delay_unit_ns };
            channel.rtt.addSample(sent.sent_at.durationTo(now), ack_delay);
        }
    }
}

/// Whether the peer has acked our packet `packet_sequence`. False once the
/// packet is `window` or more behind our newest.
pub fn isAcked(channel: *Channel, packet_sequence: u16) bool {
    const sent = channel.sent.get(packet_sequence) orelse return false;
    return sent.acked;
}

const testing = std.testing;
const Link = @import("TestLink.zig");
const atMilliseconds = Link.atMilliseconds;

test "a header survives writing and reading, and unknown flags or short packets are refused" {
    const original: Header = .{ .sequence = 65535, .ack = 7, .ack_bits = 0x8000_0001, .ack_delay = 1234, .has_acks = true };
    var bytes: [Header.size]u8 = undefined;
    original.write(&bytes);
    try testing.expectEqual(original, Header.read(&bytes).?);

    try testing.expectEqual(null, Header.read(bytes[0 .. Header.size - 1]));
    bytes[10] |= 0x80;
    try testing.expectEqual(null, Header.read(&bytes));
}

const AckTally = struct {
    /// Sequences of side 0's packets that side 1 accepted.
    received_by_peer: std.StaticBitSet(65536) = .empty,
    /// Sequences side 0 was told were acked.
    acked: std.StaticBitSet(65536) = .empty,
    acked_twice: bool = false,

    fn onPeerReceive(tally: *AckTally, received: Received) anyerror!void {
        std.debug.assert(!tally.received_by_peer.isSet(received.sequence));
        tally.received_by_peer.set(received.sequence);
    }

    fn onReceive(tally: *AckTally, received: Received) anyerror!void {
        for (received.newly_acked) |acked| {
            if (tally.acked.isSet(acked)) tally.acked_twice = true;
            tally.acked.set(acked);
        }
    }
};

test "under loss, reordering, and duplication, exactly the packets that arrived are acked, once, across the sequence wrap" {
    var link: Link = undefined;
    try link.init(testing.allocator, .{
        .loss_chance = 0.3,
        .duplicate_chance = 0.1,
        .latency = .fromMilliseconds(40),
        .jitter = .fromMilliseconds(20),
        .seed = 7,
    });
    defer link.deinit();
    link.channels[0].next_sequence = 64_000;
    const tally = try testing.allocator.create(AckTally);
    defer testing.allocator.destroy(tally);
    tally.* = .{};

    const tick_ms = 8;
    const packet_count = 3000;
    var now_ms: i64 = 0;
    for (0..packet_count + 100) |tick| {
        const now = atMilliseconds(now_ms);
        link.advance(now);
        try link.deliver(now, 1, tally, AckTally.onPeerReceive);
        try link.deliver(now, 0, tally, AckTally.onReceive);
        if (tick < packet_count) _ = try link.send(0, now, "data");
        _ = try link.send(1, now, "");
        now_ms += tick_ms;
    }

    try testing.expect(!tally.acked_twice);
    var received_count: usize = 0;
    for (0..packet_count) |i| {
        const sent_sequence: u16 = @truncate(64_000 + i);
        try testing.expectEqual(tally.received_by_peer.isSet(sent_sequence), tally.acked.isSet(sent_sequence));
        if (tally.received_by_peer.isSet(sent_sequence)) received_count += 1;
    }
    try testing.expect(received_count > packet_count / 2 and received_count < packet_count);
    try testing.expectEqual(tally.received_by_peer.count(), tally.acked.count());
}

const Capture = struct {
    packets: [400][max_packet_size]u8 = undefined,
    lens: [400]usize = undefined,

    fn bytes(capture: *const Capture, index: usize) []const u8 {
        return capture.packets[index][0..capture.lens[index]];
    }
};

test "duplicates and packets a full window behind are dropped, and a late packet inside the window is accepted once" {
    var sender: Channel = .empty;
    var receiver: Channel = .empty;
    const capture = try testing.allocator.create(Capture);
    defer testing.allocator.destroy(capture);

    for (0..400) |i| {
        const packet = try sender.write(.zero, std.mem.asBytes(&@as(u16, @intCast(i))), &capture.packets[i]);
        capture.lens[i] = packet.bytes.len;
    }

    try testing.expectEqual(0, receiver.receive(.zero, capture.bytes(0)).?.sequence);
    try testing.expectEqual(2, receiver.receive(.zero, capture.bytes(2)).?.sequence);
    const late = receiver.receive(.zero, capture.bytes(1)).?;
    try testing.expectEqual(1, late.sequence);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&@as(u16, 1)), late.payload);
    try testing.expectEqual(null, receiver.receive(.zero, capture.bytes(1)));
    try testing.expectEqual(null, receiver.receive(.zero, capture.bytes(2)));

    try testing.expectEqual(300, receiver.receive(.zero, capture.bytes(300)).?.sequence);
    try testing.expectEqual(null, receiver.receive(.zero, capture.bytes(300 - window)));
    try testing.expectEqual(300 - window + 1, receiver.receive(.zero, capture.bytes(300 - window + 1)).?.sequence);
    try testing.expectEqual(null, receiver.receive(.zero, capture.bytes(0)[0 .. Header.size - 1]));
}

test "acks name the newest packet and the 32 before it" {
    var a: Channel = .empty;
    var b: Channel = .empty;
    var buffer: [max_packet_size]u8 = undefined;

    for (0..40) |i| {
        const packet = try a.write(.zero, "", &buffer);
        if (i != 20) _ = b.receive(.zero, packet.bytes);
    }
    const reply = a.receive(.zero, (try b.write(.zero, "", &buffer)).bytes).?;

    try testing.expectEqual(ack_count - 1, reply.newly_acked.len);
    try testing.expectEqual(7, reply.newly_acked[0]);
    try testing.expectEqual(39, reply.newly_acked[reply.newly_acked.len - 1]);
    try testing.expect(!a.isAcked(20));
    try testing.expect(!a.isAcked(6));
    try testing.expect(a.isAcked(21));
}

const Ignore = struct {
    fn onReceive(_: void, _: Received) anyerror!void {}
};

test "the round trip comes out as the network latency even when the peer sends rarely" {
    var link: Link = undefined;
    try link.init(testing.allocator, .{ .latency = .fromMilliseconds(30) });
    defer link.deinit();

    var now_ms: i64 = 0;
    while (now_ms < 3000) : (now_ms += 1) {
        const now = atMilliseconds(now_ms);
        link.advance(now);
        try link.deliver(now, 1, {}, Ignore.onReceive);
        try link.deliver(now, 0, {}, Ignore.onReceive);
        if (@mod(now_ms, 8) == 0) _ = try link.send(0, now, "");
        if (@mod(now_ms, 50) == 0) _ = try link.send(1, now, "");
    }

    const rtt = link.channels[0].rtt;
    try testing.expect(rtt.sample_count > 50);
    try testing.expect(@abs(rtt.latest.nanoseconds - 60 * std.time.ns_per_ms) < 20 * std.time.ns_per_us);
    try testing.expect(@abs(rtt.smoothed.nanoseconds - 60 * std.time.ns_per_ms) < 100 * std.time.ns_per_us);
}

test "a payload too large for one packet is refused without using a sequence" {
    var channel: Channel = .empty;
    var buffer: [max_packet_size]u8 = undefined;
    const too_large: [max_payload_size + 1]u8 = @splat(0);
    try testing.expectError(error.PacketTooLarge, channel.write(.zero, &too_large, &buffer));
    const packet = try channel.write(.zero, &@as([max_payload_size]u8, @splat(1)), &buffer);
    try testing.expectEqual(0, packet.sequence);
    try testing.expectEqual(max_packet_size, packet.bytes.len);
}
