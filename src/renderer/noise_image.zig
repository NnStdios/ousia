//! The image `shaders/ousia_noise.slang` reads: random values that repeat.

const std = @import("std");

/// Must match `noise_size` in `shaders/ousia_noise.slang`.
pub const size = 256;
pub const byte_count = size * size * 4;

/// How far apart two layers of 3D noise are, so one read gets both; must match `shaders/ousia_noise.slang`.
const layer_offset = [2]u32{ 37, 17 };

/// Fills `pixels`, RGBA, with two noises: red and blue hold a value each, and
/// green and alpha the value of the layer after.
pub fn fill(pixels: *[byte_count]u8) void {
    for (0..size) |y| {
        for (0..size) |x| {
            const here: [2]u32 = .{ @intCast(x), @intCast(y) };
            const after: [2]u32 = .{ (here[0] + layer_offset[0]) % size, (here[1] + layer_offset[1]) % size };
            pixels[(y * size + x) * 4 ..][0..4].* = .{ random(here, 0), random(after, 0), random(here, 1), random(after, 1) };
        }
    }
}

/// Never change it: what games look like depends on it.
fn random(at: [2]u32, which: u32) u8 {
    // PCG's output function over the pixel's number.
    const state = (at[1] * size + at[0] + which * size * size) *% 747796405 +% 2891336453;
    const word = ((state >> @intCast((state >> 28) + 4)) ^ state) *% 277803737;
    return @truncate(((word >> 22) ^ word) >> 8);
}

/// `noisePairAt(p, 0).x` of `shaders/ousia_noise.slang`, for what must know where it draws something; 0 to 1.
pub fn noiseAt(p: [3]f32) f32 {
    return noisesAt(1, p)[0];
}

/// All of `noisePairAt(p, 0)`, as `noiseAt`.
pub fn noisePairAt(p: [3]f32) [2]f32 {
    return noisesAt(2, p);
}

fn noisesAt(comptime count: usize, p: [3]f32) [count]f32 {
    var cell: [3]i64 = undefined;
    var part: [3]f32 = undefined;
    for (p, &cell, &part) |value, *whole, *f| {
        whole.* = @intFromFloat(@floor(value));
        const over = value - @floor(value);
        f.* = over * over * (3 - 2 * over);
    }
    var sums: [count]f32 = @splat(0);
    for (0..8) |corner| {
        var weight: f32 = 1;
        var texel: [2]i64 = .{ cell[0], cell[1] };
        for (0..3) |axis| {
            const step: u1 = @truncate(corner >> @intCast(axis));
            weight *= if (step == 1) part[axis] else 1 - part[axis];
            if (axis < 2) texel[axis] += step else for (&texel, layer_offset) |*to, offset| to.* += offset * (cell[2] + step);
        }
        const at = [2]u32{ @intCast(@mod(texel[0], size)), @intCast(@mod(texel[1], size)) };
        for (&sums, 0..) |*sum, which| sum.* += weight * @as(f32, @floatFromInt(random(at, @intCast(which)))) / 255;
    }
    return sums;
}

/// `patchesAt` of `shaders/ousia_noise.slang` for a `spacing` of 0.
pub fn patchesAt(p: [3]f32, share: f32, seed: f32) f32 {
    const q: [3]f32 = .{
        0.36 * p[0] + 0.48 * p[1] - 0.8 * p[2] + seed,
        -0.8 * p[0] + 0.6 * p[1] + seed,
        0.48 * p[0] + 0.64 * p[1] + 0.6 * p[2] + seed,
    };
    const field = 0.65 * noiseAt(.{ q[0] * 0.21, q[1] * 0.21, q[2] * 0.21 }) + 0.25 * noiseAt(.{ q[1] * 0.9, q[2] * 0.9, q[0] * 0.9 }) + 0.1 * noiseAt(.{ q[2] * 3.7, q[0] * 3.7, q[1] * 3.7 });
    const edge = std.math.lerp(0.2, 0.8, share);
    const past = std.math.clamp((field - edge + 0.05) / 0.1, 0, 1);
    return 1 - past * past * (3 - 2 * past);
}

test "noise has the image's values where its cells meet, the layer after above them, and no jumps" {
    const pixels = try std.testing.allocator.create([byte_count]u8);
    defer std.testing.allocator.destroy(pixels);
    fill(pixels);
    for ([_][3]i32{ .{ 3, 7, 0 }, .{ -4, 300, 5 } }) |cell| {
        const p: [3]f32 = .{ @floatFromInt(cell[0]), @floatFromInt(cell[1]), @floatFromInt(cell[2]) };
        const x: usize = @intCast(@mod(cell[0] + 37 * cell[2], size));
        const y: usize = @intCast(@mod(cell[1] + 17 * cell[2], size));
        const texel = pixels[(y * size + x) * 4 ..][0..4];
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(texel[0])) / 255, noiseAt(p), 1e-5);
        const pair = noisePairAt(p);
        try std.testing.expectEqual(noiseAt(p), pair[0]);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(texel[2])) / 255, pair[1], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(texel[1])) / 255, noiseAt(.{ p[0], p[1], p[2] + 1 }), 1e-5);
        for (0..3) |axis| {
            var before = p;
            before[axis] -= 1e-3;
            try std.testing.expectApproxEqAbs(noiseAt(p), noiseAt(before), 1e-3);
        }
    }
}

test "green and alpha are red and blue of the layer after" {
    const pixels = try std.testing.allocator.create([byte_count]u8);
    defer std.testing.allocator.destroy(pixels);
    fill(pixels);
    for ([_][2]usize{ .{ 0, 0 }, .{ 5, 9 }, .{ 250, 255 } }) |at| {
        const here = pixels[(at[1] * size + at[0]) * 4 ..][0..4];
        const x = (at[0] + layer_offset[0]) % size;
        const y = (at[1] + layer_offset[1]) % size;
        const after = pixels[(y * size + x) * 4 ..][0..4];
        try std.testing.expectEqual(after[0], here[1]);
        try std.testing.expectEqual(after[2], here[3]);
    }
}

test "values are spread evenly" {
    const pixels = try std.testing.allocator.create([byte_count]u8);
    defer std.testing.allocator.destroy(pixels);
    fill(pixels);
    var counts: [256]u32 = @splat(0);
    for (0..size * size) |i| counts[pixels[i * 4]] += 1;
    for (counts) |count| try std.testing.expect(count > 150 and count < 400);
}
