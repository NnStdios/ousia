//! Particles in the air all round one place, mostly the view, such as snow,
//! rain, or dust. They fall and drift where they are in the world, and as
//! the place moves, those left behind come in ahead of it, so there are as
//! many everywhere. They stay out of what has a roof
//! (`Renderer.setParticleWorld`), and lie where they land.

const std = @import("std");
const core = @import("core");
const ParticleEmitter = @import("ParticleEmitter.zig");

const Aabb = core.math.Aabb;
const Vec3 = core.math.Vec3;

/// Plain data, but for the slice.
pub const Weather = @This();

/// The most emitters; more are left out.
pub const emitters_max = 16;

/// None stops the weather: what is in the air fades out in `ending_seconds`. Of each,
/// `count` is how many are there at once, and `start_radius.max`, over 0,
/// how far from `center` they are at most, m, having faded away by then.
/// They fall at `gravity / drag` m/s, and swing sideways if they `spin`;
/// `speed` is not used. Without `collision` they stay where they land, for
/// `landed_seconds`.
/// Those that blend with `.alpha` are lit by the open sky, others are as
/// bright as their colours.
emitters: []const ParticleEmitter = &.{},
/// World metres.
center: Vec3,
/// m/s. Takes along what has `drag`, sooner the more it has.
wind: Vec3 = .zero,
/// The light baked round there but for the sky's, linear RGB, what a white
/// surface sends back of it. With it only suns casting shadows light the
/// weather, as others are baked too. Null where nothing is baked.
baked_light: ?[3]f32 = null,

/// How long after it was stopped the last of it is gone, s. Must match
/// `ending_seconds` in `shaders/particle_weather.slang`.
pub const ending_seconds: f32 = 1.5;

/// The share of the particles allowed that weather takes at most, so that
/// other effects always have the rest.
const pool_share = 0.5;

/// How many of each emitter there are when `alive_max` particles are
/// allowed: all alike fewer when they are too many. In `out`.
pub fn counts(emitters: []const ParticleEmitter, alive_max: u32, out: *[emitters_max]u32) []u32 {
    const used = emitters[0..@min(emitters.len, emitters_max)];
    var wanted: f64 = 0;
    for (used) |emitter| wanted += @floatFromInt(emitter.count);
    const allowed = pool_share * @as(f64, @floatFromInt(alive_max));
    const share = if (wanted > allowed) allowed / wanted else 1;
    for (used, out[0..used.len]) |emitter, *count| count.* = @intFromFloat(@as(f64, @floatFromInt(emitter.count)) * share);
    return out[0..used.len];
}

/// Where the particles of an emitter are around `center`; must match
/// `boxLow` and `boxSize` in `shaders/particle_weather.slang`.
pub fn box(emitter: ParticleEmitter, center: Vec3) Aabb {
    const reach = emitter.start_radius.max;
    return .{
        .min = center.sub(.{ .x = reach, .y = 0.4 * reach, .z = reach }),
        .max = center.add(.{ .x = reach, .y = 0.6 * reach, .z = reach }),
    };
}

const testing = std.testing;

fn testEmitter(count: u32) ParticleEmitter {
    return .{ .count = count, .texture = null, .blend = .alpha, .lifetime_seconds = .exactly(1), .size_start = .exactly(1), .size_end = .exactly(1), .color_start = @splat(1), .color_end = @splat(1) };
}

test "weather takes half of what is allowed at most, its emitters alike" {
    var out: [emitters_max]u32 = undefined;
    const emitters = [_]ParticleEmitter{ testEmitter(3000), testEmitter(1000) };
    try testing.expectEqualSlices(u32, &.{ 3000, 1000 }, counts(&emitters, 8000, &out));
    try testing.expectEqualSlices(u32, &.{ 1536, 512 }, counts(&emitters, 4096, &out));
    try testing.expectEqualSlices(u32, &.{ 0, 0 }, counts(&emitters, 0, &out));
    const many: [emitters_max + 3]ParticleEmitter = @splat(testEmitter(std.math.maxInt(u32)));
    var sum: u32 = 0;
    for (counts(&many, 1 << 20, &out)) |count| sum += count;
    try testing.expect(sum <= 1 << 19 and sum > (1 << 19) - emitters_max);
}
