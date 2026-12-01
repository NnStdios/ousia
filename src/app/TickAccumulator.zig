//! Turns elapsed real time into whole fixed-rate simulation ticks plus a
//! render interpolation alpha. Time is banked in nanosecond-hertz units,
//! so every rate (even 60 Hz, a non-whole tick in ns) counts exactly.

const std = @import("std");

/// Plain counters; no allocation. Main thread only.
pub const TickAccumulator = @This();

/// One tick's worth of banked time; banked units are ns * Hz.
const tick_units = std.time.ns_per_s;

/// The result of one `advance`.
pub const Step = struct {
    /// Ticks to simulate now: at most `max_catch_up_ns` worth, but at least one if owed.
    ticks: u32,
    /// How far real time is past the last tick, in [0, 1); renderers
    /// interpolate between the previous and current tick by this.
    alpha: f32,
    /// Ticks skipped by the catch-up cap; nonzero means the loop fell behind.
    dropped: u64,
};

rate_hz: u32,
/// Most time one `advance` may simulate, ns, rounded down to whole ticks
/// but never below one; extra owed ticks are dropped so a slow frame cannot
/// snowball into ever slower frames. In time, so it holds at any tick rate.
max_catch_up_ns: u64,
banked: u64 = 0,

/// Starts with no time banked. `rate_hz` must be nonzero.
pub fn init(rate_hz: u32, max_catch_up_ns: u64) TickAccumulator {
    std.debug.assert(rate_hz > 0);
    return .{ .rate_hz = rate_hz, .max_catch_up_ns = max_catch_up_ns };
}

/// Changes the tick rate, keeping the current alpha. `rate_hz` must be
/// nonzero.
pub fn setRate(acc: *TickAccumulator, rate_hz: u32) void {
    std.debug.assert(rate_hz > 0);
    acc.rate_hz = rate_hz;
}

/// Banks `elapsed_ns` of real time and returns the ticks now due.
pub fn advance(acc: *TickAccumulator, elapsed_ns: u64) Step {
    acc.banked +|= elapsed_ns *| acc.rate_hz;
    const owed = acc.banked / tick_units;
    acc.banked %= tick_units;
    const ticks_max = @max(acc.max_catch_up_ns *| acc.rate_hz / tick_units, 1);
    const ticks = @min(owed, ticks_max);
    return .{
        .ticks = @intCast(ticks),
        .alpha = @as(f32, @floatFromInt(acc.banked)) / tick_units,
        .dropped = owed - ticks,
    };
}

/// Real time until the next tick is due, rounded up to a whole nanosecond.
pub fn nsUntilNextTick(acc: *const TickAccumulator) u64 {
    return std.math.divCeil(u64, tick_units - acc.banked, acc.rate_hz) catch unreachable;
}

const eight_ticks_at_128_hz = std.time.ns_per_s / 16;

test "TickAccumulator counts exact ticks at a rate with no whole-ns tick" {
    var acc = TickAccumulator.init(60, 20 * std.time.ns_per_s);
    var total: u64 = 0;
    // Uneven frames summing to exactly 10 s.
    const frames = [_]u64{ 3_000_001, 13_999_999, 16_666_667, 16_333_333 };
    for (0..200) |_| {
        for (frames) |ns| total += acc.advance(ns).ticks;
    }
    try std.testing.expectEqual(@as(u64, 600), total);
}

test "TickAccumulator alpha stays in [0, 1)" {
    var acc = TickAccumulator.init(128, eight_ticks_at_128_hz);
    var ns: u64 = 1;
    for (0..2000) |_| {
        const step = acc.advance(ns);
        try std.testing.expect(step.alpha >= 0 and step.alpha < 1);
        ns = (ns * 7919 + 13) % 9_000_000;
    }
    var exact = TickAccumulator.init(128, eight_ticks_at_128_hz);
    try std.testing.expectEqual(@as(f32, 0.5), exact.advance(std.time.ns_per_s / 256).alpha);
}

test "TickAccumulator caps catch-up and reports dropped ticks" {
    var acc = TickAccumulator.init(128, eight_ticks_at_128_hz);
    const step = acc.advance(std.time.ns_per_s);
    try std.testing.expectEqual(@as(u32, 8), step.ticks);
    try std.testing.expectEqual(@as(u64, 120), step.dropped);
    // The fraction survives the drop, so the next tick is not delayed.
    try std.testing.expectEqual(@as(u32, 1), acc.advance(std.time.ns_per_s / 128).ticks);
}

test "TickAccumulator caps catch-up in time, so a fast tick rate catches up as much time" {
    var fast = TickAccumulator.init(1000, eight_ticks_at_128_hz);
    try std.testing.expectEqual(@as(u32, 62), fast.advance(std.time.ns_per_s).ticks);
    try std.testing.expectEqual(@as(u32, 17), fast.advance(17 * std.time.ns_per_ms).ticks);
    var slow = TickAccumulator.init(1, eight_ticks_at_128_hz);
    try std.testing.expectEqual(@as(u32, 1), slow.advance(5 * std.time.ns_per_s).ticks);
}

test "TickAccumulator nsUntilNextTick lands exactly on the next tick" {
    var acc = TickAccumulator.init(60, eight_ticks_at_128_hz);
    _ = acc.advance(5_000_000);
    const wait = acc.nsUntilNextTick();
    try std.testing.expectEqual(@as(u32, 0), acc.advance(wait - 1).ticks);
    try std.testing.expectEqual(@as(u32, 1), acc.advance(1).ticks);
}

test "TickAccumulator setRate keeps alpha" {
    var acc = TickAccumulator.init(100, eight_ticks_at_128_hz);
    try std.testing.expectEqual(@as(f32, 0.5), acc.advance(5_000_000).alpha);
    acc.setRate(50);
    try std.testing.expectEqual(@as(u32, 1), acc.advance(10_000_000).ticks);
}
