const std = @import("std");
const Transport = @import("Transport.zig");
const Address = Transport.Address;
const Duration = std.Io.Duration;
const Timestamp = std.Io.Timestamp;

/// Wraps a transport and makes its sends behave like a bad network, for
/// tests: packets are lost, duplicated, and delayed, and random delay
/// reorders them. Deterministic for a given seed. Time only moves through
/// `update`. Free with `deinit`. Not thread-safe.
pub const LossyTransport = @This();

gpa: std.mem.Allocator,
inner: Transport,
options: Options,
random: std.Random.DefaultPrng,
now: Timestamp = .zero,
/// Sent packets waiting for their delivery time; the capacity is fixed.
pending: std.ArrayList(Delayed),
sent_count: u64 = 0,

pub const Options = struct {
    /// Chance from 0 to 1 that a packet is lost.
    loss_chance: f32 = 0,
    /// Chance from 0 to 1 that a packet arrives twice.
    duplicate_chance: f32 = 0,
    /// Delay every packet gets.
    latency: Duration = .zero,
    /// Most extra delay a packet gets, picked evenly at random per copy.
    jitter: Duration = .zero,
    /// Packets that can wait at once; more are lost, as on a full link.
    capacity: usize = 1024,
    seed: u64 = 0,
};

const Delayed = struct {
    deliver_at: Timestamp,
    /// Send order, so packets due at the same time keep it.
    order: u64,
    to: Address,
    len: usize,
    bytes: [Transport.max_packet_size]u8,
};

pub fn init(gpa: std.mem.Allocator, inner: Transport, options: Options) error{OutOfMemory}!LossyTransport {
    return .{
        .gpa = gpa,
        .inner = inner,
        .options = options,
        .random = .init(options.seed),
        .pending = try .initCapacity(gpa, options.capacity),
    };
}

pub fn deinit(lossy: *LossyTransport) void {
    lossy.pending.deinit(lossy.gpa);
}

/// This wrapper as a `Transport`; valid while it does not move. Receiving
/// goes straight to the inner transport.
pub fn transport(lossy: *LossyTransport) Transport {
    return .{ .ptr = lossy, .vtable = &vtable };
}

/// Moves time to `now` and sends every packet due by then to the inner
/// transport, earliest first. Errors from the inner transport count as loss.
pub fn update(lossy: *LossyTransport, now: Timestamp) void {
    lossy.now = now;
    while (lossy.nextDue()) |index| {
        const packet = lossy.pending.swapRemove(index);
        lossy.inner.send(packet.to, packet.bytes[0..packet.len]) catch {};
    }
}

fn nextDue(lossy: *const LossyTransport) ?usize {
    var best: ?usize = null;
    for (lossy.pending.items, 0..) |packet, i| {
        if (packet.deliver_at.nanoseconds > lossy.now.nanoseconds) continue;
        if (best == null or isEarlier(packet, lossy.pending.items[best.?])) best = i;
    }
    return best;
}

fn isEarlier(a: Delayed, b: Delayed) bool {
    if (a.deliver_at.nanoseconds != b.deliver_at.nanoseconds) return a.deliver_at.nanoseconds < b.deliver_at.nanoseconds;
    return a.order < b.order;
}

fn chance(lossy: *LossyTransport, probability: f32) bool {
    return lossy.random.random().float(f32) < probability;
}

fn schedule(lossy: *LossyTransport, to: Address, data: []const u8) void {
    if (lossy.pending.items.len == lossy.pending.capacity) return;
    const jitter_ns = lossy.options.jitter.nanoseconds;
    const extra: i96 = if (jitter_ns > 0) lossy.random.random().intRangeAtMost(i96, 0, jitter_ns) else 0;
    const packet = lossy.pending.addOneAssumeCapacity();
    packet.deliver_at = lossy.now.addDuration(.{ .nanoseconds = lossy.options.latency.nanoseconds + extra });
    packet.order = lossy.sent_count;
    packet.to = to;
    packet.len = data.len;
    @memcpy(packet.bytes[0..data.len], data);
    lossy.sent_count += 1;
}

const vtable: Transport.VTable = .{ .send = send, .receive = receive };

fn send(ptr: *anyopaque, to: Address, data: []const u8) Transport.SendError!void {
    const lossy: *LossyTransport = @ptrCast(@alignCast(ptr));
    if (lossy.chance(lossy.options.loss_chance)) return;
    lossy.schedule(to, data);
    if (lossy.chance(lossy.options.duplicate_chance)) lossy.schedule(to, data);
}

fn receive(ptr: *anyopaque, buffer: []u8) Transport.ReceiveError!?Transport.Datagram {
    const lossy: *LossyTransport = @ptrCast(@alignCast(ptr));
    return lossy.inner.receive(buffer);
}

const testing = std.testing;
const LoopbackTransport = @import("LoopbackTransport.zig");

const Fixture = struct {
    network: LoopbackTransport,
    sender: *LoopbackTransport.Endpoint,
    receiver: *LoopbackTransport.Endpoint,
    buffer: [Transport.max_packet_size]u8 = undefined,

    fn init(fixture: *Fixture) !void {
        fixture.network = .init(testing.allocator);
        fixture.sender = try fixture.network.open();
        fixture.receiver = try fixture.network.open();
    }

    fn deinit(fixture: *Fixture) void {
        fixture.network.deinit();
    }

    /// Sends bytes 0 to `count - 1`, one per packet.
    fn sendNumbers(fixture: *Fixture, lossy: *LossyTransport, count: u8) !void {
        for (0..count) |i| try lossy.transport().send(fixture.receiver.address, &.{@intCast(i)});
    }

    /// The first byte of every waiting packet, in arrival order.
    fn drain(fixture: *Fixture, out: *std.ArrayList(u8)) !void {
        while (try fixture.receiver.transport().receive(&fixture.buffer)) |datagram| {
            try out.append(testing.allocator, datagram.data[0]);
        }
    }
};

test "packets wait for their latency, then arrive in order" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var lossy: LossyTransport = try .init(testing.allocator, fixture.sender.transport(), .{ .latency = .fromMilliseconds(50) });
    defer lossy.deinit();
    var arrived: std.ArrayList(u8) = .empty;
    defer arrived.deinit(testing.allocator);

    try fixture.sendNumbers(&lossy, 3);
    lossy.update(.fromNanoseconds(49 * std.time.ns_per_ms));
    try fixture.drain(&arrived);
    try testing.expectEqual(0, arrived.items.len);
    lossy.update(.fromNanoseconds(50 * std.time.ns_per_ms));
    try fixture.drain(&arrived);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, arrived.items);
}

test "full loss sends nothing and full duplication sends everything twice" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arrived: std.ArrayList(u8) = .empty;
    defer arrived.deinit(testing.allocator);

    var lost: LossyTransport = try .init(testing.allocator, fixture.sender.transport(), .{ .loss_chance = 1 });
    defer lost.deinit();
    try fixture.sendNumbers(&lost, 10);
    lost.update(.zero);
    try fixture.drain(&arrived);
    try testing.expectEqual(0, arrived.items.len);

    var doubled: LossyTransport = try .init(testing.allocator, fixture.sender.transport(), .{ .duplicate_chance = 1 });
    defer doubled.deinit();
    try fixture.sendNumbers(&doubled, 2);
    doubled.update(.zero);
    try fixture.drain(&arrived);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 1, 1 }, arrived.items);
}

test "jitter reorders packets, and the same seed gives the same network" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const options: Options = .{ .loss_chance = 0.2, .duplicate_chance = 0.1, .jitter = .fromMilliseconds(30), .seed = 42 };
    var runs: [2]std.ArrayList(u8) = @splat(.empty);
    defer for (&runs) |*run| run.deinit(testing.allocator);

    for (&runs) |*run| {
        var lossy: LossyTransport = try .init(testing.allocator, fixture.sender.transport(), options);
        defer lossy.deinit();
        try fixture.sendNumbers(&lossy, 100);
        lossy.update(.fromNanoseconds(30 * std.time.ns_per_ms));
        try fixture.drain(run);
    }
    try testing.expectEqualSlices(u8, runs[0].items, runs[1].items);
    try testing.expect(runs[0].items.len > 60 and runs[0].items.len < 100);
    try testing.expect(!std.sort.isSorted(u8, runs[0].items, {}, std.sort.asc(u8)));
}

test "a full queue loses new packets" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var lossy: LossyTransport = try .init(testing.allocator, fixture.sender.transport(), .{ .capacity = 4 });
    defer lossy.deinit();
    var arrived: std.ArrayList(u8) = .empty;
    defer arrived.deinit(testing.allocator);

    try fixture.sendNumbers(&lossy, 6);
    lossy.update(.zero);
    try fixture.drain(&arrived);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3 }, arrived.items);
}
