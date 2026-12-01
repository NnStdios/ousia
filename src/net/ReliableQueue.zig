const std = @import("std");
const Channel = @import("Channel.zig");
const RoundTripTime = @import("RoundTripTime.zig");
const sequence = @import("sequence.zig");
const Timestamp = std.Io.Timestamp;
const Duration = std.Io.Duration;

/// Reliable, ordered messages with one peer, carried inside `Channel` packets.
/// Messages are cut into fragments; a fragment is resent until a packet
/// holding it is acked, and the peer hands out each message once, in send
/// order. Per packet the caller puts `write`'s block in the payload, passes
/// the sequence `Channel.send` returns to `packetSent`, and gives each
/// received packet's block to `read` and its `newly_acked` to `onAcked`.
/// Free with `deinit`. Not thread-safe.
pub const ReliableQueue = @This();

gpa: std.mem.Allocator,
/// Fragments enqueued and not yet acked, oldest first; the first has id `oldest_id`.
outgoing: std.Deque(OutgoingFragment) = .empty,
oldest_id: u16 = 0,
/// Fragments the last `write` put in its block, for `packetSent`.
written: PacketRecord = .empty,
/// The fragments each sent packet carried, by packet sequence.
packets: sequence.SequenceBuffer(PacketRecord, Channel.window) = .empty,
/// Fragments that arrived ahead of `next_id`, in slot `id % window`.
arrived: []ArrivedFragment,
/// Id of the next fragment to join onto `assembling`.
next_id: u16 = 0,
/// The fragments so far of the message being received.
assembling: std.ArrayList(u8) = .empty,
/// Complete messages back to back, waiting for `next`.
delivered: std.ArrayList(u8) = .empty,
delivered_lengths: std.Deque(u32) = .empty,
delivered_read: usize = 0,

/// Largest fragment, bytes. Leaves room in a packet for other data.
pub const fragment_size = 1024;

/// Largest message `enqueue` takes, bytes.
pub const max_message_size = 64 * 1024;

/// Fragments in flight at once: nothing past the oldest unacked fragment plus
/// this is sent, so the peer can always place what it receives.
pub const window = 256;

/// Most fragments one block carries.
pub const max_fragments_per_packet = 64;

/// Shortest wait before resending an unacked fragment. Also the wait before
/// the first round-trip sample.
pub const resend_delay_min: Duration = .fromMilliseconds(20);

/// Block layout: a fragment count byte, then per fragment its `u16` id and a
/// `u16` length whose top bit says more fragments of the message follow.
const fragment_header_size = 4;
const more_fragments_bit: u16 = 0x8000;

comptime {
    std.debug.assert(1 + fragment_header_size + fragment_size <= Channel.max_payload_size);
    std.debug.assert(fragment_size < more_fragments_bit);
    std.debug.assert(max_message_size / fragment_size < window);
}

const OutgoingFragment = struct {
    len: u16,
    more: bool,
    acked: bool = false,
    /// Null until first sent.
    sent_at: ?Timestamp = null,
    bytes: [fragment_size]u8,

    fn isDue(fragment: OutgoingFragment, now: Timestamp, resend_delay: Duration) bool {
        if (fragment.acked) return false;
        const sent_at = fragment.sent_at orelse return true;
        return sent_at.durationTo(now).nanoseconds >= resend_delay.nanoseconds;
    }
};

const ArrivedFragment = struct {
    /// Null for an empty slot.
    id: ?u16,
    len: u16,
    more: bool,
    bytes: [fragment_size]u8,
};

const PacketRecord = struct {
    ids: [max_fragments_per_packet]u16,
    len: u8,

    const empty: PacketRecord = .{ .ids = undefined, .len = 0 };
};

pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!ReliableQueue {
    const arrived = try gpa.alloc(ArrivedFragment, window);
    for (arrived) |*slot| slot.id = null;
    return .{ .gpa = gpa, .arrived = arrived };
}

pub fn deinit(queue: *ReliableQueue) void {
    queue.outgoing.deinit(queue.gpa);
    queue.gpa.free(queue.arrived);
    queue.assembling.deinit(queue.gpa);
    queue.delivered.deinit(queue.gpa);
    queue.delivered_lengths.deinit(queue.gpa);
}

/// Copies `message` in to be sent reliably. Empty messages are allowed.
pub fn enqueue(queue: *ReliableQueue, message: []const u8) error{ OutOfMemory, MessageTooLarge }!void {
    if (message.len > max_message_size) return error.MessageTooLarge;
    const count = @max(1, (message.len + fragment_size - 1) / fragment_size);
    try queue.outgoing.ensureUnusedCapacity(queue.gpa, count);
    for (0..count) |i| {
        const part = message[i * fragment_size .. @min((i + 1) * fragment_size, message.len)];
        var fragment: OutgoingFragment = .{ .len = @intCast(part.len), .more = i + 1 < count, .bytes = undefined };
        @memcpy(fragment.bytes[0..part.len], part);
        queue.outgoing.pushBackAssumeCapacity(fragment);
    }
}

/// Whether every enqueued message has been acked.
pub fn isEmpty(queue: *const ReliableQueue) bool {
    return queue.outgoing.len == 0;
}

/// Fills `out` with a block of the fragments due at `now`, oldest first, and
/// returns its length; with nothing due it is one byte. A fragment is due if
/// never sent, or unacked for `rtt.smoothed + 4 * rtt.variation`, at least
/// `resend_delay_min`. `out` holds at least one byte.
pub fn write(queue: *ReliableQueue, now: Timestamp, rtt: RoundTripTime, out: []u8) usize {
    std.debug.assert(out.len >= 1);
    const resend_delay = resendDelay(rtt);
    queue.written = .empty;
    var len: usize = 1;
    for (0..@min(queue.outgoing.len, window)) |index| {
        if (queue.written.len == max_fragments_per_packet) break;
        const fragment = queue.outgoing.atPtr(index);
        if (!fragment.isDue(now, resend_delay)) continue;
        if (out.len - len < fragment_header_size + fragment.len) break;

        const id = queue.oldest_id +% @as(u16, @intCast(index));
        const length_field = fragment.len | if (fragment.more) more_fragments_bit else 0;
        std.mem.writeInt(u16, out[len..][0..2], id, .little);
        std.mem.writeInt(u16, out[len + 2 ..][0..2], length_field, .little);
        @memcpy(out[len + fragment_header_size ..][0..fragment.len], fragment.bytes[0..fragment.len]);
        len += fragment_header_size + fragment.len;

        fragment.sent_at = now;
        queue.written.ids[queue.written.len] = id;
        queue.written.len += 1;
    }
    out[0] = queue.written.len;
    return len;
}

fn resendDelay(rtt: RoundTripTime) Duration {
    const estimate = rtt.smoothed.nanoseconds + 4 * rtt.variation.nanoseconds;
    return .{ .nanoseconds = @max(estimate, resend_delay_min.nanoseconds) };
}

/// Records that the block from the last `write` went out in the packet
/// `packet_sequence`, so an ack of that packet acks its fragments.
pub fn packetSent(queue: *ReliableQueue, packet_sequence: u16) void {
    if (queue.packets.insert(packet_sequence)) |record| record.* = queue.written;
    queue.written = .empty;
}

/// Marks the fragments in our packets `packet_sequences` as delivered, and
/// drops acked messages from the front of the queue.
pub fn onAcked(queue: *ReliableQueue, packet_sequences: []const u16) void {
    const sendable = @min(queue.outgoing.len, window);
    for (packet_sequences) |packet_sequence| {
        const record = queue.packets.get(packet_sequence) orelse continue;
        for (record.ids[0..record.len]) |id| {
            const index = id -% queue.oldest_id;
            if (index < sendable) queue.outgoing.atPtr(index).acked = true;
        }
        record.len = 0;
    }
    while (queue.outgoing.frontPtr()) |fragment| {
        if (!fragment.acked) break;
        _ = queue.outgoing.popFront();
        queue.oldest_id +%= 1;
    }
}

pub const ReadError = error{
    /// The block is cut short or breaks the format; drop the peer.
    Malformed,
    /// The peer's message grew past `max_message_size`; drop the peer.
    MessageTooLarge,
    OutOfMemory,
};

/// Takes in a block from a packet `Channel.receive` accepted and returns how
/// many bytes of `bytes` it used. Fragments already received are ignored.
/// Messages it completes are handed out by `next`. After an error the queue
/// is in an unknown state.
pub fn read(queue: *ReliableQueue, bytes: []const u8) ReadError!usize {
    if (bytes.len < 1) return error.Malformed;
    if (queue.delivered_lengths.len == 0) {
        queue.delivered.clearRetainingCapacity();
        queue.delivered_read = 0;
    }
    const count = bytes[0];
    if (count > max_fragments_per_packet) return error.Malformed;
    var offset: usize = 1;
    for (0..count) |_| {
        if (bytes.len - offset < fragment_header_size) return error.Malformed;
        const id = std.mem.readInt(u16, bytes[offset..][0..2], .little);
        const length_field = std.mem.readInt(u16, bytes[offset + 2 ..][0..2], .little);
        const len = length_field & ~more_fragments_bit;
        offset += fragment_header_size;
        if (len > fragment_size or bytes.len - offset < len) return error.Malformed;
        try queue.accept(id, length_field & more_fragments_bit != 0, bytes[offset..][0..len]);
        offset += len;
    }
    return offset;
}

fn accept(queue: *ReliableQueue, id: u16, more: bool, fragment: []const u8) ReadError!void {
    const ahead = id -% queue.next_id;
    if (sequence.newerThan(queue.next_id, id)) return;
    if (ahead >= window) return error.Malformed;
    const slot = &queue.arrived[id % window];
    if (slot.id != null) return;
    slot.* = .{ .id = id, .len = @intCast(fragment.len), .more = more, .bytes = undefined };
    @memcpy(slot.bytes[0..fragment.len], fragment);
    try queue.joinArrived();
}

fn joinArrived(queue: *ReliableQueue) ReadError!void {
    while (true) {
        const slot = &queue.arrived[queue.next_id % window];
        if (slot.id == null) return;
        if (queue.assembling.items.len + slot.len > max_message_size) return error.MessageTooLarge;
        try queue.assembling.appendSlice(queue.gpa, slot.bytes[0..slot.len]);
        if (!slot.more) try queue.deliverAssembled();
        slot.id = null;
        queue.next_id +%= 1;
    }
}

fn deliverAssembled(queue: *ReliableQueue) error{OutOfMemory}!void {
    try queue.delivered_lengths.pushBack(queue.gpa, @intCast(queue.assembling.items.len));
    try queue.delivered.appendSlice(queue.gpa, queue.assembling.items);
    queue.assembling.clearRetainingCapacity();
}

/// The next received message in send order, or null when none is complete.
/// Valid until the next `read`. Drain it every time after `read`.
pub fn next(queue: *ReliableQueue) ?[]const u8 {
    const len = queue.delivered_lengths.popFront() orelse return null;
    const message = queue.delivered.items[queue.delivered_read..][0..len];
    queue.delivered_read += len;
    return message;
}

const testing = std.testing;
const Link = @import("TestLink.zig");
const atMilliseconds = Link.atMilliseconds;

/// Every block `write` produces at time zero, until nothing more is due.
fn writeAll(queue: *ReliableQueue, blocks: *std.ArrayList([]u8)) !void {
    var buffer: [Channel.max_payload_size]u8 = undefined;
    var packet_sequence: u16 = 0;
    while (true) : (packet_sequence += 1) {
        const len = queue.write(.zero, .empty, &buffer);
        if (len == 1) return;
        queue.packetSent(packet_sequence);
        try blocks.append(testing.allocator, try testing.allocator.dupe(u8, buffer[0..len]));
    }
}

fn freeBlocks(blocks: *std.ArrayList([]u8)) void {
    for (blocks.items) |block| testing.allocator.free(block);
    blocks.deinit(testing.allocator);
}

test "messages of every fragment boundary size arrive whole and in order, with packets reversed and repeated" {
    var sender: ReliableQueue = try .init(testing.allocator);
    defer sender.deinit();
    var receiver: ReliableQueue = try .init(testing.allocator);
    defer receiver.deinit();
    const sizes = [_]usize{ 0, 1, fragment_size - 1, fragment_size, fragment_size + 1, 2 * fragment_size, max_message_size, 3 };
    var messages: [sizes.len][]u8 = undefined;
    for (&messages, sizes, 0..) |*message, size, i| {
        message.* = try testing.allocator.alloc(u8, size);
        for (message.*, 0..) |*byte, j| byte.* = @truncate(i *% 31 +% j);
        try sender.enqueue(message.*);
    }
    defer for (messages) |message| testing.allocator.free(message);
    var blocks: std.ArrayList([]u8) = .empty;
    defer freeBlocks(&blocks);
    try writeAll(&sender, &blocks);

    var index = blocks.items.len;
    while (index > 0) {
        index -= 1;
        try testing.expectEqual(blocks.items[index].len, try receiver.read(blocks.items[index]));
    }
    for (blocks.items) |block| _ = try receiver.read(block);
    for (messages) |message| try testing.expectEqualSlices(u8, message, receiver.next().?);
    try testing.expectEqual(null, receiver.next());
}

test "an unacked fragment is resent after the round trip plus four variations, and never once acked" {
    var queue: ReliableQueue = try .init(testing.allocator);
    defer queue.deinit();
    var out: [Channel.max_payload_size]u8 = undefined;
    var rtt: RoundTripTime = .empty;
    rtt.addSample(.fromMilliseconds(50), .zero);
    const full_block = 1 + fragment_header_size + "hello".len;

    try queue.enqueue("hello");
    try testing.expectEqual(full_block, queue.write(atMilliseconds(0), rtt, &out));
    queue.packetSent(0);
    try testing.expectEqual(1, queue.write(atMilliseconds(149), rtt, &out));
    queue.packetSent(1);
    try testing.expectEqual(full_block, queue.write(atMilliseconds(150), rtt, &out));
    queue.packetSent(2);
    queue.onAcked(&.{ 1, 0 });
    try testing.expect(queue.isEmpty());
    try testing.expectEqual(1, queue.write(atMilliseconds(1000), rtt, &out));
    queue.onAcked(&.{2});
    try testing.expect(queue.isEmpty());
}

test "before any round-trip sample a fragment is resent after the minimum delay" {
    var queue: ReliableQueue = try .init(testing.allocator);
    defer queue.deinit();
    var out: [Channel.max_payload_size]u8 = undefined;
    try queue.enqueue("x");
    try testing.expect(queue.write(atMilliseconds(0), .empty, &out) > 1);
    try testing.expectEqual(1, queue.write(atMilliseconds(19), .empty, &out));
    try testing.expect(queue.write(atMilliseconds(20), .empty, &out) > 1);
}

test "no more than the window of fragments is in flight, and acks let more go" {
    var queue: ReliableQueue = try .init(testing.allocator);
    defer queue.deinit();
    for (0..window + 10) |_| try queue.enqueue("");
    var blocks: std.ArrayList([]u8) = .empty;
    defer freeBlocks(&blocks);
    try writeAll(&queue, &blocks);

    var fragment_count: usize = 0;
    for (blocks.items) |block| fragment_count += block[0];
    try testing.expectEqual(window, fragment_count);
    try testing.expectEqual(max_fragments_per_packet, blocks.items[0][0]);

    queue.onAcked(&.{0});
    var out: [Channel.max_payload_size]u8 = undefined;
    _ = queue.write(.zero, .empty, &out);
    try testing.expectEqual(10, out[0]);
    try testing.expectEqual(window, std.mem.readInt(u16, out[1..3], .little));
}

/// A block holding one fragment.
fn fragmentBlock(out: []u8, id: u16, length_field: u16, data_len: usize) []u8 {
    out[0] = 1;
    std.mem.writeInt(u16, out[1..3], id, .little);
    std.mem.writeInt(u16, out[3..5], length_field, .little);
    @memset(out[5..][0..data_len], 0);
    return out[0 .. 5 + data_len];
}

test "blocks a well-behaved peer cannot send are refused" {
    var queue: ReliableQueue = try .init(testing.allocator);
    defer queue.deinit();
    var out: [2 * fragment_size]u8 = undefined;
    try testing.expectError(error.Malformed, queue.read(""));
    try testing.expectError(error.Malformed, queue.read(&.{ 1, 0, 0, 5 }));
    try testing.expectError(error.Malformed, queue.read(&.{max_fragments_per_packet + 1}));
    try testing.expectError(error.Malformed, queue.read(fragmentBlock(&out, 0, 4, 3)));
    try testing.expectError(error.Malformed, queue.read(fragmentBlock(&out, 0, fragment_size + 1, fragment_size + 1)));
    try testing.expectError(error.Malformed, queue.read(fragmentBlock(&out, window, 0, 0)));
    try testing.expectEqual(1, try queue.read(&.{ 0, 0xff }));
}

test "a message is refused past the size limit, when sending and when received" {
    var sender: ReliableQueue = try .init(testing.allocator);
    defer sender.deinit();
    const too_large = try testing.allocator.alloc(u8, max_message_size + 1);
    defer testing.allocator.free(too_large);
    try testing.expectError(error.MessageTooLarge, sender.enqueue(too_large));

    var receiver: ReliableQueue = try .init(testing.allocator);
    defer receiver.deinit();
    var out: [1 + fragment_header_size + fragment_size]u8 = undefined;
    const full_fragments = max_message_size / fragment_size;
    for (0..full_fragments) |id| {
        _ = try receiver.read(fragmentBlock(&out, @intCast(id), fragment_size | more_fragments_bit, fragment_size));
    }
    try testing.expectError(error.MessageTooLarge, receiver.read(fragmentBlock(&out, full_fragments, 1, 1)));
}

/// The test message number `index`: its size and bytes follow from the
/// index, so the receiver can check what it got without a copy.
fn testMessage(index: u32, buffer: *[max_message_size]u8) []const u8 {
    var prng: std.Random.DefaultPrng = .init(index);
    const random = prng.random();
    const len: usize = switch (index) {
        0 => max_message_size,
        1 => 2 * fragment_size,
        else => switch (random.uintLessThan(u8, 20)) {
            0 => 0,
            1 => random.intRangeAtMost(usize, fragment_size + 1, 5 * fragment_size),
            else => random.intRangeAtMost(usize, 1, 200),
        },
    };
    random.bytes(buffer[0..len]);
    return buffer[0..len];
}

const Side = struct {
    queue: ReliableQueue,
    /// Messages enqueued here so far.
    sent_count: u32 = 0,
    /// Messages from the peer handed out so far.
    received_count: u32 = 0,

    fn onReceive(side: *Side, received: Channel.Received) anyerror!void {
        try testing.expectEqual(received.payload.len, try side.queue.read(received.payload));
        side.queue.onAcked(received.newly_acked);
    }

    fn checkMessages(side: *Side, buffer: *[max_message_size]u8) !void {
        while (side.queue.next()) |message| {
            try testing.expectEqualSlices(u8, testMessage(side.received_count, buffer), message);
            side.received_count += 1;
        }
    }

    fn sendPacket(side: *Side, link: *Link, index: usize, now: Timestamp) !void {
        var block: [Channel.max_payload_size]u8 = undefined;
        const len = side.queue.write(now, link.channels[index].rtt, &block);
        side.queue.packetSent(try link.send(index, now, block[0..len]));
    }
};

test "under 30% loss, reordering, and duplication, every message arrives exactly once and in order, across the id wrap" {
    var link: Link = undefined;
    try link.init(testing.allocator, .{
        .loss_chance = 0.3,
        .duplicate_chance = 0.1,
        .latency = .fromMilliseconds(40),
        .jitter = .fromMilliseconds(20),
        .seed = 11,
    });
    defer link.deinit();
    var sides: [2]Side = undefined;
    for (&sides) |*side| side.* = .{ .queue = try .init(testing.allocator) };
    defer for (&sides) |*side| side.queue.deinit();
    for (&sides) |*side| {
        side.queue.oldest_id = 65_000;
        side.queue.next_id = 65_000;
    }
    const buffer = try testing.allocator.create([max_message_size]u8);
    defer testing.allocator.destroy(buffer);

    const message_counts = [2]u32{ 2000, 300 };
    const tick_ms = 8;
    var now_ms: i64 = 0;
    var tick: u32 = 0;
    while (tick < 10_000) : (tick += 1) {
        const now = atMilliseconds(now_ms);
        link.advance(now);
        for (&sides, 0..) |*side, i| {
            try link.deliver(now, i, side, Side.onReceive);
            try side.checkMessages(buffer);
        }
        if (sides[0].received_count == message_counts[1] and sides[1].received_count == message_counts[0]) break;
        for (&sides, message_counts, 0..) |*side, count, i| {
            const per_tick: u32 = if (i == 0) 2 else @intFromBool(tick % 4 == 0);
            for (0..per_tick) |_| {
                if (side.sent_count == count) break;
                try side.queue.enqueue(testMessage(side.sent_count, buffer));
                side.sent_count += 1;
            }
            try side.sendPacket(&link, i, now);
        }
        now_ms += tick_ms;
    }

    try testing.expectEqual(message_counts[0], sides[1].received_count);
    try testing.expectEqual(message_counts[1], sides[0].received_count);
    try testing.expect(sides[1].queue.next_id -% 65_000 > 1000);
}
