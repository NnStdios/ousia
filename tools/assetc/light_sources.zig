//! How much of a lightmap made elsewhere is light from lamps, which clouds do not
//! dim. Such a one does not say; but a bake of the same map tells how the light of
//! its lamps, of its sun, and of the sky each spread. How strong each was is then
//! what makes the three together come nearest to the lightmap in most places.

const std = @import("std");
const lightmap_bake = @import("lightmap_bake.zig");
const Image = lightmap_bake.Image;
const SkyImage = lightmap_bake.SkyImage;
const Sources = lightmap_bake.Sources;

/// The light of lamps, of the sun, and of the sky.
const parts = 3;

/// Darker or brighter than these, texels say little: they are off the map, or cut off.
const dark = 0.004;
const bright = 0.9;
/// Between lights darker than this it hardly counts how many times brighter one is.
const off_least = 0.02;
/// Texels that a bake found less light than this at say nothing.
const parts_least = 1e-5;
/// As many are looked at, or a few more.
const spots_most = 20000;
/// How closely it is worked out, and how strong or weak one may be, as powers of e.
const step_least = 0.01;
const strength_most = 12;

const Spot = struct { value: f32, from: [parts]f32 };

/// Gives `sky`, of the map that `light` lights, the share of lamps by what `sources` a bake found.
pub fn weigh(allocator: std.mem.Allocator, light: Image, sky: *SkyImage, sources: []const Sources) error{OutOfMemory}!void {
    const strengths = try strengthsOf(allocator, light, sky, sources);
    for (sky.direction, sky.color, sources) |*direction, color, from| {
        const each = partsOf(color, from);
        const lamps = each[0] * strengths[0];
        direction[3] = lightmap_bake.lampsShare(.{ lamps, each[1] * strengths[1] + each[2] * strengths[2] });
    }
}

fn partsOf(sky_color: [4]f32, from: Sources) [parts]f32 {
    return .{ from[0], from[1], lightmap_bake.luminance(sky_color[0..3].*) };
}

/// Those that have what they add up to as many times too bright in one place as too dark in another. By the middle and
/// not by squares, or the many places that a bake sees otherwise than another baker would decide.
fn strengthsOf(allocator: std.mem.Allocator, light: Image, sky: *const SkyImage, sources: []const Sources) error{OutOfMemory}![parts]f32 {
    var spots: std.ArrayList(Spot) = .empty;
    defer spots.deinit(allocator);
    const every = @max(light.texels.len / spots_most, 1);
    // A step that shares nothing with the image's width, or whole columns of it would be all there is.
    var i: usize = 0;
    while (i < light.texels.len) : (i += every | 1) {
        const value = lightmap_bake.luminance(light.texels[i][0..3].*);
        const from = partsOf(sky.color[i], sources[i]);
        if (value < dark or value > bright or @reduce(.Add, @as(@Vector(parts, f32), from)) < parts_least) continue;
        try spots.append(allocator, .{ .value = value, .from = from });
    }
    // As powers of e.
    var strengths: [parts]f32 = @splat(0);
    var least = offBy(spots.items, strengths);
    var step: f32 = 2;
    while (step > step_least) {
        var is_better = false;
        for (0..parts) |part| for ([_]f32{ step, -step }) |more| {
            var other = strengths;
            other[part] = std.math.clamp(other[part] + more, -strength_most, strength_most);
            const off = offBy(spots.items, other);
            if (off >= least) continue;
            strengths = other;
            least = off;
            is_better = true;
        };
        if (!is_better) step /= 2;
    }
    for (&strengths) |*strength| strength.* = @exp(strength.*);
    return strengths;
}

/// How much brighter or darker `spots` are than their parts with `strengths` add up to, as a power of e, on average.
fn offBy(spots: []const Spot, strengths: [parts]f32) f32 {
    var sum: f64 = 0;
    for (spots) |spot| {
        var value: f32 = 0;
        for (spot.from, strengths) |from, strength| value += from * @exp(strength);
        sum += @abs(@log((value + off_least) / (spot.value + off_least)));
    }
    return @floatCast(sum / @as(f64, @floatFromInt(@max(spots.len, 1))));
}

const testing = std.testing;

test "how strong lamps were is found out, and where only daylight falls none of the light is theirs" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    const count = 512;
    var texels: [count][4]f32 = undefined;
    var color: [count][4]f32 = undefined;
    var direction: [count][4]f32 = undefined;
    var sources: [count]Sources = undefined;
    for (&texels, &color, &direction, &sources, 0..) |*texel, *open, *toward, *from, i| {
        const sees = 0.3 * random.float(f32);
        open.* = .{ sees, sees, sees, 1 };
        toward.* = @splat(0);
        // A third of them each in a room, in the open, and before a lit window.
        from.* = .{ if (i % 3 == 1) 0 else 0.01 * random.float(f32), if (i % 3 == 0) 0 else random.float(f32) };
        if (i % 3 == 0) open.* = @splat(0);
        const value = 20 * from[0] + 0.4 * from[1] + 0.8 * open[0];
        texel.* = .{ value, value, value, 1 };
    }
    // Cut off, as images are.
    texels[5] = @splat(1);
    var sky: SkyImage = .{ .width = count, .height = 1, .color = &color, .direction = &direction };
    try weigh(testing.allocator, .{ .width = count, .height = 1, .texels = &texels }, &sky, &sources);
    for (direction, texels, sources, 0..) |toward, texel, from, i| {
        if (i == 5 or texel[0] < 1e-6) continue;
        try testing.expectApproxEqAbs(20 * from[0] / texel[0], toward[3], 0.02);
    }
}
