//! How the wind comes in gusts: waves that go over the world with it, so that
//! one is seen to come nearer, pass, and go on. The same at a place for all
//! that ask.

const std = @import("std");
const math = @import("math.zig");

const Vec3 = math.Vec3;

/// Plain data. All zero is a wind that never changes.
pub const Gusts = @This();

/// How far each of the waves has gone, radians.
phases: [waves.len]f32 = @splat(0),
/// From 0, always the same, to 1, from still air to more than twice the wind.
strength: f32 = 0,

/// Has the waves go on with a `wind`, m/s. Call once a frame.
pub fn advance(gusts: *Gusts, wind: Vec3, seconds: f32) void {
    for (&gusts.phases, waves) |*phase, wave| {
        phase.* = @mod(phase.* + (wave.x * wind.x + wave.z * wind.z) * seconds, std.math.tau);
    }
}

/// How a `wind` blows at `place` now, m/s.
pub fn at(gusts: Gusts, wind: Vec3, place: Vec3) Vec3 {
    const harder = 1 + gusts.strength * gusts.surge(place);
    const aside = gusts.strength * aside_most * @cos(gusts.angleOf(1, place));
    return .{ .x = harder * wind.x + aside * wind.z, .y = harder * wind.y, .z = harder * wind.z - aside * wind.x };
}

/// From -0.5 between two gusts to 1.5 in the hardest one: they are shorter and harder than what is between them.
fn surge(gusts: Gusts, place: Vec3) f32 {
    var sum: f32 = 0;
    for (waves, 0..) |wave, i| sum += wave.share * @sin(gusts.angleOf(i, place));
    return sum * (1 + 0.5 * sum);
}

fn angleOf(gusts: Gusts, wave: usize, place: Vec3) f32 {
    return waves[wave].x * place.x + waves[wave].z * place.z - gusts.phases[wave];
}

/// Radians for each m, and how much of the whole it is. Those that never line up do not repeat.
const Wave = struct { x: f32, z: f32, share: f32 };
const waves = [_]Wave{
    .{ .x = 0.065, .z = 0.045, .share = 0.5 },
    .{ .x = -0.055, .z = 0.135, .share = 0.3 },
    .{ .x = 0.215, .z = -0.105, .share = 0.2 },
};
/// How far it turns aside in them, of its speed.
const aside_most = 0.35;

const testing = std.testing;

test "gusts go with the wind, and it blows about as hard as without them on the whole" {
    const wind: Vec3 = .{ .x = 6, .y = 0, .z = 2 };
    const place: Vec3 = .{ .x = 3, .y = 1, .z = -7 };
    var gusts: Gusts = .{ .strength = 1 };
    const before = gusts.at(wind, place);
    gusts.advance(wind, 1.5);
    const after = gusts.at(wind, place.add(wind.scale(1.5)));
    try testing.expectApproxEqAbs(before.x, after.x, 1e-3);
    try testing.expectApproxEqAbs(before.z, after.z, 1e-3);
    var sum: f32 = 0;
    var least: f32 = 100;
    var most: f32 = 0;
    const steps = 20000;
    for (0..steps) |_| {
        gusts.advance(wind, 0.1);
        const speed = gusts.at(wind, place).length();
        sum += speed / steps;
        least = @min(least, speed);
        most = @max(most, speed);
    }
    try testing.expectApproxEqRel(wind.length(), sum, 0.15);
    try testing.expect(least < 0.65 * wind.length() and most > 1.9 * wind.length());
}

test "without strength the wind is the same everywhere" {
    var gusts: Gusts = .{};
    const wind: Vec3 = .{ .x = 6, .y = 0, .z = 2 };
    gusts.advance(wind, 3);
    try testing.expectEqual(wind, gusts.at(wind, .{ .x = 9, .y = 4, .z = 1 }));
}
