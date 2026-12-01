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
