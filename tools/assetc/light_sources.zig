//! What of a lightmap made elsewhere is light from lamps, which clouds do not
//! dim. Such a one does not say; but a bake of the same map tells how the light of
//! its lamps, of its sun, and of the sky each spread. How strong each was is then
//! what makes the three together come nearest to the lightmap in most places.

const std = @import("std");
const lightmap_bake = @import("lightmap_bake.zig");
const Image = lightmap_bake.Image;
const SkyImage = lightmap_bake.SkyImage;
const Sources = lightmap_bake.Sources;

/// The light of each kind of lamps, of the sun, and of the sky.
const parts = lamp_kinds + 2;
const lamp_kinds = lightmap_bake.lamp_kinds;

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

/// Gives the lamps of `sky`, of the map that `light` lights, the strength and colour they have in that, by what `sources`
/// a bake found; returns how many times as bright those of each kind are as it took them to be, by channel.
pub fn weigh(allocator: std.mem.Allocator, light: Image, sky: *SkyImage, sources: []const Sources) error{OutOfMemory}![lamp_kinds][3]f32 {
    var strengths: [lamp_kinds][3]f32 = undefined;
    for (0..3) |channel| {
        const found = try strengthsOf(allocator, light, sky, sources, channel);
        for (&strengths, found[0..lamp_kinds]) |*strength, value| strength[channel] = value;
    }
    for (sky.lamps, sources, light.texels) |*lamp, from, all| {
        // They are a part of it. Right beside one, where a lamp's size and shape matter, a bake finds many times as much.
        for (lamp[0..3], lightmap_bake.lampsOf(from, strengths), all[0..3]) |*value, found, most| value.* = @min(found, most);
    }
    return strengths;
}

/// Those that have what they add up to as many times too bright in one place as too dark in another. By the middle and
/// not by squares, or the many places that a bake sees otherwise than another baker would decide.
fn strengthsOf(allocator: std.mem.Allocator, light: Image, sky: *const SkyImage, sources: []const Sources, channel: usize) error{OutOfMemory}![parts]f32 {
    var spots: std.ArrayList(Spot) = .empty;
    defer spots.deinit(allocator);
    const every = @max(light.texels.len / spots_most, 1);
    // A step that shares nothing with the image's width, or whole columns of it would be all there is.
    var i: usize = 0;
    while (i < light.texels.len) : (i += every | 1) {
        const texel = light.texels[i][0..3].*;
        var from: [parts]f32 = undefined;
        for (from[0..lamp_kinds], 0..) |*lamps, kind| lamps.* = sources[i][3 * kind + channel];
        from[lamp_kinds..].* = .{ sources[i][lightmap_bake.by_day], sky.color[i][channel] };
        if (lightmap_bake.luminance(texel) < dark or @max(texel[0], texel[1], texel[2]) > bright or @reduce(.Add, @as(@Vector(parts, f32), from)) < parts_least) continue;
        try spots.append(allocator, .{ .value = texel[channel], .from = from });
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

test "how strong lamps were and their colour is found out, and where only daylight falls none of the light is theirs" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    const count = 512;
    var texels: [count][4]f32 = undefined;
    var color: [count][4]f32 = undefined;
    var direction: [count][4]f32 = undefined;
    var lamps: [count][4]f32 = undefined;
    var sources: [count]Sources = undefined;
    for (&texels, &color, &direction, &lamps, &sources, 0..) |*texel, *open, *toward, *lamp, *from, i| {
        const sees = if (i % 3 == 0) 0 else 0.3 * random.float(f32);
        open.* = .{ sees, sees, sees, 1 };
        toward.* = @splat(0);
        lamp.* = @splat(0);
        // A third of them each in a room, in the open, and before a lit window. Of two kinds of lamps, which glow alike
        // but were not as strong.
        const near = if (i % 3 == 1) 0 else 0.01 * random.float(f32);
        const other = if (i % 3 == 1) 0 else 0.01 * random.float(f32);
        from.* = @splat(0);
        lightmap_bake.addLamp(from, 0, @splat(near));
        lightmap_bake.addLamp(from, 1, @splat(other));
        from[lightmap_bake.by_day] = if (i % 3 == 0) 0 else random.float(f32);
        const day = 0.4 * from[lightmap_bake.by_day] + 0.8 * sees;
        texel.* = .{ 20 * near + 3 * other + day, 15 * near + 6 * other + day, 5 * near + 9 * other + day, 1 };
    }
    // Cut off, as images are.
    texels[5] = @splat(1);
    var sky: SkyImage = .{ .width = count, .height = 1, .color = &color, .direction = &direction, .lamps = &lamps };
    const strengths = try weigh(testing.allocator, .{ .width = count, .height = 1, .texels = &texels }, &sky, &sources);
    for (strengths[0..2], [_][3]f32{ .{ 20, 15, 5 }, .{ 3, 6, 9 } }) |found, were| for (found, were) |strength, was| {
        try testing.expectApproxEqRel(was, strength, 0.05);
    };
    for (&lamps, sources, 0..) |lamp, from, i| {
        if (i % 3 == 1) try testing.expectEqual(0, lamp[0]);
        try testing.expectApproxEqAbs(@min(15 * from[1] + 6 * from[4], texels[i][1]), lamp[1], 0.006);
        try testing.expect(lamp[0] <= texels[i][0]);
    }
}
