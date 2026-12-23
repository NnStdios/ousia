//! The particle bursts played but not yet handed to the GPU, and how long
//! those handed over may live. Time only moves with `step`, and a frame that
//! is never recorded loses nothing. Knows nothing of the GPU.

const std = @import("std");
const ParticleBurst = @import("ParticleBurst.zig");
const ParticleEmitter = @import("ParticleEmitter.zig");

/// Owns the list; free with `deinit`. Main thread only.
pub const ParticleBursts = @This();

/// How much longer particles are counted as alive: the GPU adds up their
/// ages in 32-bit floats, which drift by less for lives under 2 minutes.
const life_slack = 1.01;

/// A burst to be born with the next frame recorded.
pub const Pending = struct {
    burst: ParticleBurst,
    /// From `ParticleKinds.take`.
    kind: u32,
    /// `clock` when it was played.
    played_at: f64,
};

gpa: std.mem.Allocator,
pending: std.ArrayList(Pending) = .empty,
/// Seconds stepped in all.
clock: f64 = 0,
/// `clock` when a frame was last recorded.
recorded_clock: f64 = 0,
/// `clock` when everything handed over is dead.
busy_until: f64 = 0,

pub fn init(gpa: std.mem.Allocator) ParticleBursts {
    return .{ .gpa = gpa };
}

pub fn deinit(bursts: *ParticleBursts) void {
    bursts.pending.deinit(bursts.gpa);
}

/// `clock` when particles of `emitter` played now are all dead.
pub fn endOf(bursts: *const ParticleBursts, emitter: ParticleEmitter) f64 {
    return bursts.clock + @as(f64, emitter.lifetime_seconds.max) * life_slack;
}

/// Adds `burst`, of kind `kind`, to be born with the next frame recorded.
pub fn play(bursts: *ParticleBursts, burst: ParticleBurst, kind: u32) std.mem.Allocator.Error!void {
    try bursts.pending.append(bursts.gpa, .{ .burst = burst, .kind = kind, .played_at = bursts.clock });
}

/// Moves time on, forgetting bursts whose particles would all be dead before
/// they are born, so none pile up while no frame is recorded.
pub fn step(bursts: *ParticleBursts, seconds: f32) void {
    bursts.clock += seconds;
    var kept: usize = 0;
    for (bursts.pending.items) |pending| {
        if (bursts.secondsSincePlayed(pending) >= pending.burst.emitter.lifetime_seconds.max) continue;
        bursts.pending.items[kept] = pending;
        kept += 1;
    }
    bursts.pending.shrinkRetainingCapacity(kept);
}

/// How old `pending`'s particles are.
pub fn secondsSincePlayed(bursts: *const ParticleBursts, pending: Pending) f32 {
    return @floatCast(bursts.clock - pending.played_at);
}

/// How far particles already handed over are behind.
pub fn secondsSinceRecorded(bursts: *const ParticleBursts) f32 {
    return @floatCast(bursts.clock - bursts.recorded_clock);
}

/// Whether nothing waits to be born and everything handed over was seen dead.
pub fn isIdle(bursts: *const ParticleBursts) bool {
    return bursts.pending.items.len == 0 and bursts.recorded_clock >= bursts.busy_until;
}

/// Notes that a frame was recorded with everything pending and all time so far.
pub fn recorded(bursts: *ParticleBursts) void {
    for (bursts.pending.items) |pending| {
        const life = @as(f64, pending.burst.emitter.lifetime_seconds.max) * life_slack;
        bursts.busy_until = @max(bursts.busy_until, pending.played_at + life);
    }
    bursts.pending.clearRetainingCapacity();
    bursts.recorded_clock = bursts.clock;
}

/// Forgets every burst, as if none was ever played.
pub fn clear(bursts: *ParticleBursts) void {
    bursts.pending.clearRetainingCapacity();
    bursts.busy_until = bursts.recorded_clock;
}

const testing = std.testing;

fn testBurst(lifetime: ParticleEmitter.Range) ParticleBurst {
    return .{
        .emitter = .{
            .count = 1,
            .texture = null,
            .blend = .alpha,
            .lifetime_seconds = lifetime,
            .size_start = .exactly(1),
            .size_end = .exactly(1),
            .color_start = @splat(1),
            .color_end = @splat(1),
        },
        .origin = .{ .x = 0, .y = 0, .z = 0 },
        .seed = 0,
    };
}

test "a burst waits through frames that are not recorded, growing older" {
    var bursts: ParticleBursts = .init(testing.allocator);
    defer bursts.deinit();
    try testing.expect(bursts.isIdle());
    try bursts.play(testBurst(.{ .min = 0.5, .max = 2 }), 0);
    bursts.step(0.25);
    try testing.expect(!bursts.isIdle());
    bursts.step(0.25);
    try testing.expectEqual(1, bursts.pending.items.len);
    try testing.expectApproxEqAbs(0.5, bursts.secondsSincePlayed(bursts.pending.items[0]), 1e-6);
    try testing.expectApproxEqAbs(0.5, bursts.secondsSinceRecorded(), 1e-6);
    bursts.recorded();
    try testing.expectEqual(0, bursts.pending.items.len);
    try testing.expectEqual(0, bursts.secondsSinceRecorded());
}

test "particles are stepped until a frame was recorded after the last one's end" {
    var bursts: ParticleBursts = .init(testing.allocator);
    defer bursts.deinit();
    try bursts.play(testBurst(.exactly(1)), 0);
    bursts.step(0.1);
    bursts.recorded();
    bursts.step(0.5);
    bursts.recorded();
    try testing.expect(!bursts.isIdle());
    bursts.step(5);
    try testing.expect(!bursts.isIdle());
    bursts.recorded();
    try testing.expect(bursts.isIdle());
}

test "bursts do not pile up while nothing is recorded" {
    var bursts: ParticleBursts = .init(testing.allocator);
    defer bursts.deinit();
    for (0..1000) |_| {
        try bursts.play(testBurst(.exactly(0.5)), 0);
        bursts.step(0.1);
    }
    try testing.expect(bursts.pending.items.len <= 5);
}

test "clearing leaves nothing to do" {
    var bursts: ParticleBursts = .init(testing.allocator);
    defer bursts.deinit();
    try bursts.play(testBurst(.exactly(3)), 0);
    bursts.step(0.1);
    bursts.recorded();
    try bursts.play(testBurst(.exactly(3)), 0);
    bursts.clear();
    try testing.expect(bursts.isIdle());
}
