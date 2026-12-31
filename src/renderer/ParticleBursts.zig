//! The particle bursts played but not yet handed to the GPU, and how long
//! those handed over may live. Time only moves with `step`, and a frame that
//! is never recorded loses nothing. Knows nothing of the GPU.

const std = @import("std");
const core = @import("core");
const ParticleBurst = @import("ParticleBurst.zig");
const ParticleEmitter = @import("ParticleEmitter.zig");
const Weather = @import("Weather.zig");

const Aabb = core.math.Aabb;
const Vec3 = core.math.Vec3;

/// Owns the list; free with `deinit`. Main thread only.
pub const ParticleBursts = @This();

/// How much longer particles are counted as alive: the GPU adds up their
/// ages in 32-bit floats, which drift by less for lives under 2 minutes.
const life_slack = 1.01;
/// Added to a cloud's every side, m, for positions added up in 32-bit floats.
const cloud_slack = 0.01;

/// A burst waiting to be born, or some of whose particles may live.
pub const Played = struct {
    burst: ParticleBurst,
    /// From `ParticleKinds.take`.
    kind: u32,
    /// `clock` when it was played.
    played_at: f64,
    /// As of the last frame recorded, how far a gravity of 1 m/s^2 moved its
    /// particles, m; depends on the steps it was added up in.
    fallen: f64 = 0,
    /// The fastest shape its particles may have met, m/s, if they collide.
    pushed: f32 = 0,
    /// For weather, whose particles are born again, `clock` when it was
    /// stopped, or infinity; null for a burst.
    stopped_at: ?f64 = null,

    /// `clock` when its last particle is dead.
    fn end(played: Played) f64 {
        if (played.stopped_at) |stopped_at| return stopped_at + @as(f64, Weather.ending_seconds) * life_slack;
        return played.played_at + @as(f64, played.burst.emitter.lifetime_seconds.max) * life_slack;
    }
};

gpa: std.mem.Allocator,
/// To be born with the next frame recorded.
pending: std.ArrayList(Played) = .empty,
/// Handed over already.
living: std.ArrayList(Played) = .empty,
/// Seconds stepped in all.
clock: f64 = 0,
/// `clock` when a frame was last recorded.
recorded_clock: f64 = 0,
/// What weather is all round.
weather_center: Vec3 = .zero,

pub fn init(gpa: std.mem.Allocator) ParticleBursts {
    return .{ .gpa = gpa };
}

pub fn deinit(bursts: *ParticleBursts) void {
    bursts.pending.deinit(bursts.gpa);
    bursts.living.deinit(bursts.gpa);
}

/// `clock` when particles of `emitter` played now are all dead.
pub fn endOf(bursts: *const ParticleBursts, emitter: ParticleEmitter) f64 {
    return bursts.clock + @as(f64, emitter.lifetime_seconds.max) * life_slack;
}

/// Adds `burst`, of kind `kind`, to be born with the next frame recorded.
pub fn play(bursts: *ParticleBursts, burst: ParticleBurst, kind: u32) std.mem.Allocator.Error!void {
    try bursts.living.ensureUnusedCapacity(bursts.gpa, bursts.pending.items.len + 1);
    try bursts.pending.append(bursts.gpa, .{ .burst = burst, .kind = kind, .played_at = bursts.clock });
}

/// Adds `burst` of kind `kind` as weather, there until `stopWeather`.
pub fn playWeather(bursts: *ParticleBursts, burst: ParticleBurst, kind: u32) std.mem.Allocator.Error!void {
    try bursts.play(burst, kind);
    bursts.pending.items[bursts.pending.items.len - 1].stopped_at = std.math.inf(f64);
}

/// Has the weather of `kind` fade out in `Weather.ending_seconds`, or be gone with the next frame recorded.
pub fn stopWeather(bursts: *ParticleBursts, kind: u32, at_once: bool) void {
    for (bursts.pending.items, 0..) |played, i| {
        if (played.kind != kind or played.stopped_at == null) continue;
        _ = bursts.pending.orderedRemove(i);
        break;
    }
    for (bursts.living.items) |*played| {
        if (played.kind == kind and played.stopped_at != null) played.stopped_at = if (at_once) -std.math.inf(f64) else bursts.clock;
    }
}

/// Has weather still going on born again, its particles having been lost.
pub fn restartWeather(bursts: *ParticleBursts) std.mem.Allocator.Error!void {
    var i: usize = 0;
    while (i < bursts.living.items.len) {
        const played = bursts.living.items[i];
        if (played.stopped_at != std.math.inf(f64)) {
            i += 1;
            continue;
        }
        try bursts.pending.append(bursts.gpa, played);
        _ = bursts.living.orderedRemove(i);
    }
}

/// Moves time on, forgetting bursts whose particles would all be dead before
/// they are born, so none pile up while no frame is recorded.
pub fn step(bursts: *ParticleBursts, seconds: f32) void {
    bursts.clock += seconds;
    var kept: usize = 0;
    for (bursts.pending.items) |played| {
        if (played.stopped_at == null and bursts.secondsSincePlayed(played) >= played.burst.emitter.lifetime_seconds.max) continue;
        bursts.pending.items[kept] = played;
        kept += 1;
    }
    bursts.pending.shrinkRetainingCapacity(kept);
}

/// How old `played`'s particles are.
pub fn secondsSincePlayed(bursts: *const ParticleBursts, played: Played) f32 {
    return @floatCast(bursts.clock - played.played_at);
}

/// How far particles already handed over are behind.
pub fn secondsSinceRecorded(bursts: *const ParticleBursts) f32 {
    return @floatCast(bursts.clock - bursts.recorded_clock);
}

/// Whether nothing waits to be born and everything handed over was seen dead.
pub fn isIdle(bursts: *const ParticleBursts) bool {
    return bursts.pending.items.len == 0 and bursts.living.items.len == 0;
}

/// The most particles that may be alive in the next frame recorded.
pub fn countMax(bursts: *const ParticleBursts) u32 {
    var count: u32 = 0;
    for ([_][]const Played{ bursts.living.items, bursts.pending.items }) |list| {
        for (list) |played| count +|= played.burst.emitter.count;
    }
    return count;
}

/// Whether any particle that may be alive must be drawn far to near.
pub fn needOrder(bursts: *const ParticleBursts) bool {
    for ([_][]const Played{ bursts.living.items, bursts.pending.items }) |list| {
        for (list) |played| if (played.burst.emitter.sorted and played.burst.emitter.blend != .additive) return true;
    }
    return false;
}

fn collides(played: Played) bool {
    return played.burst.emitter.collision != null or played.stopped_at != null;
}

/// Whether any particle that may be alive collides, as all weather does.
pub fn collide(bursts: *const ParticleBursts) bool {
    for ([_][]const Played{ bursts.living.items, bursts.pending.items }) |list| {
        for (list) |played| if (collides(played)) return true;
    }
    return false;
}

/// Notes that everything within `reach` m of `position` may be met by
/// something moving at `speed` m/s, which carries particles that collide
/// farther. Returns whether any may be there.
pub fn meet(bursts: *ParticleBursts, position: Vec3, reach: f32, speed: f32) bool {
    var met = false;
    for ([_][]Played{ bursts.living.items, bursts.pending.items }) |list| {
        for (list) |*played| {
            if (!collides(played.*) or !isNear(bursts.cloud(played.*), position, reach)) continue;
            played.pushed = @max(played.pushed, speed);
            met = true;
        }
    }
    return met;
}

fn isNear(box: Aabb, position: Vec3, reach: f32) bool {
    const nearest_point: Vec3 = .{
        .x = std.math.clamp(position.x, box.min.x, box.max.x),
        .y = std.math.clamp(position.y, box.min.y, box.max.y),
        .z = std.math.clamp(position.z, box.min.z, box.max.z),
    };
    return position.sub(nearest_point).length() <= reach;
}

/// Notes that a frame was recorded with everything pending and all time so far.
pub fn recorded(bursts: *ParticleBursts) void {
    bursts.living.appendSliceAssumeCapacity(bursts.pending.items);
    bursts.pending.clearRetainingCapacity();
    var kept: usize = 0;
    for (bursts.living.items) |played| {
        if (played.end() <= bursts.clock) continue;
        bursts.living.items[kept] = played;
        bursts.living.items[kept].fallen = bursts.fallenNow(played);
        kept += 1;
    }
    bursts.living.shrinkRetainingCapacity(kept);
    bursts.recorded_clock = bursts.clock;
}

/// Forgets every burst, as if none was ever played.
pub fn clear(bursts: *ParticleBursts) void {
    bursts.pending.clearRetainingCapacity();
    bursts.living.clearRetainingCapacity();
}

/// `Played.fallen` of the next frame recorded.
fn fallenNow(bursts: *const ParticleBursts, played: Played) f64 {
    const step_seconds = bursts.clock - @max(played.played_at, bursts.recorded_clock);
    return played.fallen + step_seconds * (bursts.clock - played.played_at);
}

/// A box holding all weather that may be there in the next frame recorded; null without any.
pub fn weatherCloud(bursts: *const ParticleBursts) ?Aabb {
    var all: ?Aabb = null;
    for ([_][]const Played{ bursts.living.items, bursts.pending.items }) |list| {
        for (list) |played| {
            if (played.stopped_at == null) continue;
            const box = bursts.cloud(played);
            all = if (all) |other| other.merged(box) else box;
        }
    }
    return all;
}

/// Writes boxes holding every other particle that may be alive in the next
/// frame recorded, drawn any way round, into `out`, and returns those used: one
/// for each burst, or for bursts close together when there are too many.
pub fn clouds(bursts: *const ParticleBursts, out: []Aabb) []Aabb {
    var count: usize = 0;
    for ([_][]const Played{ bursts.living.items, bursts.pending.items }) |list| {
        for (list) |played| {
            if (played.stopped_at != null) continue;
            const box = bursts.cloud(played);
            if (count < out.len) {
                out[count] = box;
                count += 1;
            } else {
                const near = nearest(out, box);
                near.* = near.merged(box);
            }
        }
    }
    return out[0..count];
}

fn cloud(bursts: *const ParticleBursts, played: Played) Aabb {
    const emitter = played.burst.emitter;
    const seconds = @min(bursts.secondsSincePlayed(played), emitter.lifetime_seconds.max);
    const half_diagonal = 0.71; // of a square 1 m wide, rounded up
    const margin = @max(largest(emitter.size_start), largest(emitter.size_end)) * @max(emitter.landed_growth, 1) * half_diagonal + streakOf(emitter) + cloud_slack;
    if (played.stopped_at != null) {
        // One at rest stands on its lower side.
        const every_side: Vec3 = .{ .x = 2 * margin, .y = 2 * margin, .z = 2 * margin };
        const box = Weather.box(emitter, bursts.weather_center);
        return .{ .min = box.min.sub(every_side), .max = box.max.add(every_side) };
    }
    var radius = largest(emitter.start_radius) + (largest(emitter.speed) + played.burst.velocity.length() + emitter.wind.length()) * seconds + margin;
    const fall: f32 = @floatCast(emitter.gravity * bursts.fallenNow(played));
    if (emitter.collision) |collision| {
        // Any surface may turn it any way, and a moving one send it on faster.
        radius += @abs(fall) + (1 + collision.bounce) * played.pushed * seconds;
        return .fromCenterHalf(played.burst.origin, .{ .x = radius, .y = radius, .z = radius });
    }
    var box: Aabb = .fromCenterHalf(played.burst.origin, .{ .x = radius, .y = radius, .z = radius });
    box.min.y -= @max(fall, 0);
    box.max.y += @max(-fall, 0);
    return box;
}

/// How long the longest of them are drawn, m.
fn streakOf(emitter: ParticleEmitter) f32 {
    if (emitter.streak_seconds == 0) return 0;
    const falling = @abs(emitter.gravity) * if (emitter.drag > 0) @min(1 / emitter.drag, emitter.lifetime_seconds.max) else emitter.lifetime_seconds.max;
    return emitter.streak_seconds * (largest(emitter.speed) + emitter.wind.length() + falling);
}

fn largest(range: ParticleEmitter.Range) f32 {
    return @max(@abs(range.min), @abs(range.max));
}

fn nearest(boxes: []Aabb, box: Aabb) *Aabb {
    var best = &boxes[0];
    var best_distance = std.math.inf(f32);
    for (boxes) |*candidate| {
        const distance = middle(candidate.*).sub(middle(box)).length();
        if (distance < best_distance) {
            best = candidate;
            best_distance = distance;
        }
    }
    return best;
}

fn middle(box: Aabb) Vec3 {
    return box.min.add(box.max).scale(0.5);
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
    try testing.expectEqual(1, bursts.countMax());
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

test "clouds hold the fastest and largest particles, however uneven the steps" {
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    for (0..200) |_| {
        var bursts: ParticleBursts = .init(testing.allocator);
        defer bursts.deinit();
        var burst = testBurst(.exactly(3));
        const emitter = &burst.emitter;
        emitter.speed = .{ .min = -4 * random.float(f32), .max = 4 * random.float(f32) };
        emitter.start_radius = .{ .min = 0, .max = random.float(f32) };
        emitter.size_end = .exactly(random.float(f32) * 2);
        emitter.gravity = random.float(f32) * 40 - 20;
        emitter.drag = random.float(f32) * 3;
        emitter.wind.x = random.float(f32) * 20 - 10;
        burst.velocity = .{ .x = random.float(f32) * 6 - 3, .y = random.float(f32) * 2, .z = 0 };
        try bursts.play(burst, 0);
        const angle = random.float(f32) * std.math.tau;
        const direction: Vec3 = .{ .x = 0, .y = @cos(angle), .z = @sin(angle) };
        const speed = if (random.boolean()) emitter.speed.min else emitter.speed.max;
        var position = direction.scale(emitter.start_radius.max);
        var velocity = direction.scale(speed).add(burst.velocity);
        while (bursts.clock < 2.9) {
            const seconds = 0.001 + random.float(f32) * 0.3;
            bursts.step(seconds);
            if (bursts.clock >= 3) break;
            if (random.boolean()) continue; // a frame not recorded, caught up with in one step
            const behind: f32 = @floatCast(bursts.clock - bursts.recorded_clock);
            velocity = emitter.wind.add(velocity.sub(emitter.wind).scale(@exp(-emitter.drag * behind)));
            velocity.y -= emitter.gravity * behind;
            position = position.add(velocity.scale(behind));
            var boxes: [1]Aabb = undefined;
            const reach = @max(1, emitter.size_end.max) * std.math.sqrt1_2;
            const extent: Vec3 = .{ .x = reach, .y = reach, .z = reach };
            const box = bursts.clouds(&boxes)[0];
            try testing.expect(box.contains(position.add(extent)) and box.contains(position.sub(extent)));
            bursts.recorded();
        }
    }
}

test "clouds of particles that collide reach as far up and sideways as they could fall, and are carried" {
    var bursts: ParticleBursts = .init(testing.allocator);
    defer bursts.deinit();
    var burst = testBurst(.exactly(3));
    burst.emitter.gravity = 10;
    try bursts.play(burst, 0);
    try testing.expect(!bursts.collide() and !bursts.meet(.zero, 1, 5));
    burst.emitter.collision = .{ .bounce = 1 };
    try bursts.play(burst, 0);
    try testing.expect(bursts.collide());
    bursts.step(1);
    var boxes: [2]Aabb = undefined;
    // A single step falls 10 m, and the particle's half diagonal is 0.71 m.
    try testing.expectApproxEqAbs(10.72, bursts.clouds(&boxes)[1].max.x, 1e-3);
    try testing.expect(boxes[0].max.x < 1);
    try testing.expect(!bursts.meet(.{ .x = 15, .y = 0, .z = 0 }, 4, 5));
    try testing.expect(bursts.meet(.{ .x = 15, .y = 0, .z = 0 }, 5, 5));
    try testing.expectApproxEqAbs(20.72, bursts.clouds(&boxes)[1].max.y, 1e-3);
}

test "one kind that needs an order has all of them sorted, for as long as it may live" {
    var bursts: ParticleBursts = .init(testing.allocator);
    defer bursts.deinit();
    var sparks = testBurst(.exactly(9));
    sparks.emitter.blend = .additive;
    try bursts.play(sparks, 0);
    var dust = testBurst(.exactly(9));
    dust.emitter.sorted = false;
    try bursts.play(dust, 1);
    try testing.expect(!bursts.needOrder());
    try bursts.play(testBurst(.exactly(1)), 2);
    try testing.expect(bursts.needOrder());
    bursts.recorded();
    try testing.expect(bursts.needOrder());
    bursts.step(2);
    bursts.recorded();
    try testing.expect(!bursts.needOrder());
}

test "bursts past the most boxes join the nearest" {
    var bursts: ParticleBursts = .init(testing.allocator);
    defer bursts.deinit();
    for ([_]f32{ 0, 100, 98 }) |x| {
        var burst = testBurst(.exactly(1));
        burst.origin.x = x;
        try bursts.play(burst, 0);
    }
    var boxes: [2]Aabb = undefined;
    const found = bursts.clouds(&boxes);
    try testing.expectEqual(2, found.len);
    try testing.expect(found[0].max.x < 1);
    try testing.expect(found[1].min.x < 98 and found[1].max.x > 100);
}

test "weather goes on until it is stopped, and is born again when its particles are lost" {
    var bursts: ParticleBursts = .init(testing.allocator);
    defer bursts.deinit();
    var snow = testBurst(.exactly(2));
    snow.emitter.start_radius = .exactly(10);
    try bursts.playWeather(snow, 3);
    bursts.step(100);
    try testing.expectEqual(1, bursts.pending.items.len);
    bursts.recorded();
    bursts.step(100);
    bursts.recorded();
    try testing.expectEqual(1, bursts.living.items.len);
    try testing.expect(bursts.collide());

    try bursts.restartWeather();
    try testing.expectEqual(0, bursts.living.items.len);
    bursts.recorded();
    bursts.stopWeather(3, false);
    bursts.step(Weather.ending_seconds - 0.1);
    bursts.recorded();
    try testing.expectEqual(1, bursts.living.items.len);
    try bursts.restartWeather();
    try testing.expectEqual(0, bursts.pending.items.len);
    bursts.step(0.2);
    bursts.recorded();
    try testing.expect(bursts.isIdle());

    // Gone at once is still a frame in which the GPU buries it.
    try bursts.playWeather(snow, 3);
    bursts.recorded();
    bursts.stopWeather(3, true);
    try testing.expect(!bursts.isIdle());
    bursts.recorded();
    try testing.expect(bursts.isIdle());
}

test "weather's cloud goes with its middle, and is not among those of bursts" {
    var bursts: ParticleBursts = .init(testing.allocator);
    defer bursts.deinit();
    try testing.expectEqual(null, bursts.weatherCloud());
    var snow = testBurst(.exactly(2));
    snow.emitter.start_radius = .{ .min = 0, .max = 10 };
    try bursts.playWeather(snow, 0);
    try bursts.play(testBurst(.exactly(2)), 1);
    var out: [4]Aabb = undefined;
    try testing.expectEqual(1, bursts.clouds(&out).len);
    bursts.weather_center = .{ .x = 100, .y = 0, .z = 0 };
    const cloud_box = bursts.weatherCloud().?;
    try testing.expect(cloud_box.min.x < 90 and cloud_box.min.x > 87 and cloud_box.max.x > 110 and cloud_box.min.y < -4 and cloud_box.max.y > 6);
}
