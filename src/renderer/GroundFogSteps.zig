//! When ground fog is due its next steps, and what stirs it: steps are all
//! as long, however long frames are, and what a frame that is never recorded
//! was told is kept for the next. Knows nothing of the GPU.

const std = @import("std");
const core = @import("core");
const GroundFog = @import("GroundFog.zig");

const Aabb = core.math.Aabb;
const Vec3 = core.math.Vec3;
const Stirrer = GroundFog.Stirrer;

/// Allocates nothing.
pub const GroundFogSteps = @This();

/// How long a step is, s.
pub const step_seconds: f32 = 1.0 / 60.0;
/// The most steps in one frame; the time of the others is lost.
pub const steps_max = 3;
/// The most things that stir at once.
pub const stirrers_max = 64;
/// Slower than this stirs nothing, m/s.
const speed_min = 0.05;

/// Not stepped yet.
seconds: f32 = 0,
stirrers: [stirrers_max]Stirrer = undefined,
/// Of each, how far it is from the nearest fog, m.
distances: [stirrers_max]f32 = undefined,
stirrer_count: usize = 0,

/// Lets `seconds` more pass, `stirrers` being all there are now. Those past
/// `stirrers_max` are left out, the farthest from any of `fogs` first.
pub fn add(steps: *GroundFogSteps, seconds: f32, stirrers: []const Stirrer, fogs: []const GroundFog) void {
    // More than is ever stepped is not kept, so nothing builds up while no frame is recorded.
    steps.seconds = @min(steps.seconds + @max(seconds, 0), (steps_max + 1) * step_seconds);
    steps.stirrer_count = 0;
    for (stirrers) |stirrer| {
        // One NaN or infinity would spread through the whole fog, for as long as it is shown.
        if (!isFinite(stirrer.position) or !isFinite(stirrer.velocity)) continue;
        if (stirrer.velocity.length() < speed_min) continue;
        steps.keep(stirrer, distanceToFogs(stirrer, fogs));
    }
}

fn isFinite(v: Vec3) bool {
    return std.math.isFinite(v.x) and std.math.isFinite(v.y) and std.math.isFinite(v.z);
}

fn keep(steps: *GroundFogSteps, stirrer: Stirrer, away: f32) void {
    var index = steps.stirrer_count;
    if (index == stirrers_max) {
        index = std.mem.findMax(f32, &steps.distances);
        if (away >= steps.distances[index]) return;
    } else steps.stirrer_count += 1;
    steps.stirrers[index] = stirrer;
    steps.distances[index] = away;
}

/// What stirs the next steps.
pub fn stirring(steps: *const GroundFogSteps) []const Stirrer {
    return steps.stirrers[0..steps.stirrer_count];
}

/// How many steps the next frame recorded takes.
pub fn due(steps: *const GroundFogSteps) u32 {
    return @min(steps.whole(), steps_max);
}

/// How far that frame is past its last step toward the next, 0 to 1.
pub fn share(steps: *const GroundFogSteps) f32 {
    const past = steps.seconds / step_seconds - @as(f32, @floatFromInt(steps.whole()));
    return std.math.clamp(past, 0, 1);
}

/// Notes that a frame was recorded with the steps that were due.
pub fn recorded(steps: *GroundFogSteps) void {
    steps.seconds = steps.share() * step_seconds;
}

fn whole(steps: *const GroundFogSteps) u32 {
    // Frames as long as a step must not take none and then two, for a rounding error.
    return @intFromFloat(steps.seconds / step_seconds + 1e-3);
}

/// How far `stirrer` is from the nearest of `fogs`, 0 in one.
fn distanceToFogs(stirrer: Stirrer, fogs: []const GroundFog) f32 {
    var nearest = std.math.inf(f32);
    for (fogs) |fog| nearest = @min(nearest, distance(boundsOf(stirrer), fog.bounds()));
    return nearest;
}

/// The box holding `stirrer`.
pub fn boundsOf(stirrer: Stirrer) Aabb {
    const side: Vec3 = .{ .x = stirrer.radius, .y = 0, .z = stirrer.radius };
    return .{ .min = stirrer.position.sub(side), .max = stirrer.position.add(side).add(.{ .x = 0, .y = stirrer.height, .z = 0 }) };
}

/// Between the nearest points of two boxes, m.
pub fn distance(a: Aabb, b: Aabb) f32 {
    const gap: Vec3 = .{
        .x = @max(a.min.x - b.max.x, b.min.x - a.max.x, 0),
        .y = @max(a.min.y - b.max.y, b.min.y - a.max.y, 0),
        .z = @max(a.min.z - b.max.z, b.min.z - a.max.z, 0),
    };
    return gap.length();
}

const testing = std.testing;

fn runner(x: f32) Stirrer {
    return .{ .position = .{ .x = x, .y = 0, .z = 0 }, .velocity = .{ .x = 5, .y = 0, .z = 0 }, .radius = 0.4, .height = 1.8 };
}

const test_fog: GroundFog = .{ .position = .zero, .size = .{ .x = 4, .y = 0.6, .z = 4 } };

test "steps come every sixtieth of a second, however long frames are" {
    for ([_]f32{ 1.0 / 1000.0, 1.0 / 240.0, 1.0 / 60.0, 1.0 / 30.0 }) |frame| {
        var steps: GroundFogSteps = .{};
        var taken: u32 = 0;
        var last_moment: f32 = -1;
        const frames: u32 = @intFromFloat(@round(2 / frame));
        for (0..frames) |_| {
            steps.add(frame, &.{}, &.{});
            const due_now = steps.due();
            const share_now = steps.share();
            steps.recorded();
            taken += due_now;
            // What is drawn never goes back.
            const moment = @as(f32, @floatFromInt(taken)) + share_now;
            try testing.expect(moment >= last_moment - 1e-3);
            last_moment = moment;
            try testing.expectApproxEqAbs(share_now, steps.share(), 1e-3);
        }
        try testing.expect(taken >= 119 and taken <= 120);
    }
}

test "after a long pause only a few steps are due, and the rest is forgotten" {
    var steps: GroundFogSteps = .{};
    steps.add(100, &.{}, &.{});
    try testing.expectEqual(steps_max, steps.due());
    steps.recorded();
    try testing.expectEqual(0, steps.due());
}

test "time and stirrers wait through frames that are not recorded" {
    var steps: GroundFogSteps = .{};
    steps.add(0.01, &.{runner(0)}, &.{test_fog});
    try testing.expectEqual(0, steps.due());
    // Not recorded.
    steps.add(0.01, &.{runner(1)}, &.{test_fog});
    try testing.expectEqual(1, steps.due());
    try testing.expectEqual(1, steps.due());
    try testing.expectEqualSlices(Stirrer, &.{runner(1)}, steps.stirring());
    steps.recorded();
    try testing.expectEqual(0, steps.due());
}

test "past the most stirrers, those farthest from any fog are left out" {
    var steps: GroundFogSteps = .{};
    var all: [stirrers_max + 10]Stirrer = undefined;
    for (&all, 0..) |*stirrer, i| stirrer.* = runner(@floatFromInt(all.len - i));
    steps.add(0, &all, &.{test_fog});
    try testing.expectEqual(stirrers_max, steps.stirring().len);
    for (steps.stirring()) |stirrer| try testing.expect(stirrer.position.x <= stirrers_max);
}

test "what is nowhere or infinitely fast stirs nothing" {
    var steps: GroundFogSteps = .{};
    var nowhere = runner(0);
    nowhere.position.z = std.math.nan(f32);
    var fast = runner(0);
    fast.velocity.x = std.math.inf(f32);
    var unknown = runner(0);
    unknown.velocity.x = std.math.nan(f32);
    steps.add(0, &.{ nowhere, fast, unknown, runner(1) }, &.{test_fog});
    try testing.expectEqualSlices(Stirrer, &.{runner(1)}, steps.stirring());
}

test "what stands still stirs nothing" {
    var steps: GroundFogSteps = .{};
    var standing = runner(0);
    standing.velocity = .zero;
    steps.add(0, &.{ standing, runner(0) }, &.{test_fog});
    try testing.expectEqual(1, steps.stirring().len);
}
