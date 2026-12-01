//! Mip chains for `texture_import`: each level is a box filter of the one
//! before, exact for odd sizes. Colour images average in linear light and
//! weigh colour by alpha, so a level neither darkens nor grows dark fringes
//! around transparent texels; data images average every channel as stored.

const std = @import("std");

pub const ColorSpace = enum {
    /// Colour images: sRGB-encoded with straight alpha.
    srgb,
    /// Data images (masks, normal maps): averaged as stored.
    linear,
};

/// Pixels along one side of mip `level` of a `size`-pixel image.
pub fn levelSize(size: u32, level: u32) u32 {
    return @max(1, size >> @intCast(level));
}

/// Levels in a full chain down to 1x1.
pub fn levelCount(width: u32, height: u32) u32 {
    return std.math.log2_int(u32, @max(width, height)) + 1;
}

/// Premultiplied linear RGB and alpha, then plain RGB, which stands in
/// where a whole area is transparent and has no weighted colour.
const Texel = @Vector(8, f32);

/// The full chain down to 1x1 from `rgba` (four bytes per pixel, rows top
/// first), full size first, each level laid out the same; level 0 is a copy.
/// The levels and the outer slice are owned by `allocator`.
pub fn generate(allocator: std.mem.Allocator, rgba: []const u8, width: u32, height: u32, color_space: ColorSpace) error{OutOfMemory}![][]u8 {
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);
    const levels = try allocator.alloc([]u8, levelCount(width, height));
    var done: usize = 0;
    errdefer {
        for (levels[0..done]) |level| allocator.free(level);
        allocator.free(levels);
    }
    levels[0] = try allocator.dupe(u8, rgba);
    done = 1;

    var texels = try allocator.alloc(Texel, rgba.len / 4);
    defer allocator.free(texels);
    for (texels, 0..) |*texel, i| texel.* = toTexel(rgba[i * 4 ..][0..4].*, color_space);

    for (levels[1..], 1..) |*level, index| {
        const source_width = levelSize(width, @intCast(index - 1));
        const source_height = levelSize(height, @intCast(index - 1));
        const next = try downsample(allocator, texels, source_width, source_height);
        allocator.free(texels);
        texels = next;
        level.* = try allocator.alloc(u8, texels.len * 4);
        for (texels, 0..) |texel, i| level.*[i * 4 ..][0..4].* = fromTexel(texel, color_space);
        done += 1;
    }
    return levels;
}

/// Halves both sides (rounding down, at least 1): rows first, then columns.
fn downsample(allocator: std.mem.Allocator, source: []const Texel, width: u32, height: u32) error{OutOfMemory}![]Texel {
    const new_width = @max(1, width / 2);
    const new_height = @max(1, height / 2);
    const rows = try allocator.alloc(Texel, @as(usize, new_width) * height);
    defer allocator.free(rows);
    for (0..height) |y| {
        resampleLine(rows[y * new_width ..], 1, new_width, source[y * width ..], 1, width);
    }
    const result = try allocator.alloc(Texel, @as(usize, new_width) * new_height);
    for (0..new_width) |x| {
        resampleLine(result[x..], new_width, new_height, rows[x..], new_width, height);
    }
    return result;
}

/// Box-filters a line of `source_len` texels into `dest_len`, each output
/// averaging the source span it covers, partial texels by their overlap.
fn resampleLine(dest: []Texel, dest_stride: usize, dest_len: u32, source: []const Texel, source_stride: usize, source_len: u32) void {
    const scale = @as(f64, @floatFromInt(source_len)) / @as(f64, @floatFromInt(dest_len));
    for (0..dest_len) |i| {
        const begin = @as(f64, @floatFromInt(i)) * scale;
        const end = begin + scale;
        var sum: Texel = @splat(0);
        var j: usize = @intFromFloat(@floor(begin));
        while (@as(f64, @floatFromInt(j)) < end and j < source_len) : (j += 1) {
            const j_start: f64 = @floatFromInt(j);
            const overlap = @min(end, j_start + 1) - @max(begin, j_start);
            sum += source[j * source_stride] * @as(Texel, @splat(@floatCast(overlap)));
        }
        dest[i * dest_stride] = sum / @as(Texel, @splat(@floatCast(scale)));
    }
}

fn toTexel(rgba: [4]u8, color_space: ColorSpace) Texel {
    var plain: [4]f32 = undefined;
    for (&plain, rgba) |*channel, byte| channel.* = @as(f32, @floatFromInt(byte)) / 255;
    if (color_space == .linear) return .{ plain[0], plain[1], plain[2], plain[3], 0, 0, 0, 0 };
    const linear = [3]f32{ srgbToLinear(plain[0]), srgbToLinear(plain[1]), srgbToLinear(plain[2]) };
    const alpha = plain[3];
    return .{ linear[0] * alpha, linear[1] * alpha, linear[2] * alpha, alpha, linear[0], linear[1], linear[2], 0 };
}

/// Below this alpha the weighted colour is mostly rounding error.
const min_weighted_alpha = 1.0 / 1024.0;

fn fromTexel(texel: Texel, color_space: ColorSpace) [4]u8 {
    if (color_space == .linear) return .{ toByte(texel[0]), toByte(texel[1]), toByte(texel[2]), toByte(texel[3]) };
    const alpha = texel[3];
    const channels: [8]f32 = texel;
    var rgb: [3]f32 = undefined;
    for (&rgb, 0..) |*channel, i| {
        channel.* = if (alpha >= min_weighted_alpha) channels[i] / alpha else channels[4 + i];
    }
    return .{ toByte(linearToSrgb(rgb[0])), toByte(linearToSrgb(rgb[1])), toByte(linearToSrgb(rgb[2])), toByte(alpha) };
}

fn toByte(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

/// An sRGB-encoded value, 0 to 1, as linear light.
pub fn srgbToLinear(value: f32) f32 {
    return if (value <= 0.04045) value / 12.92 else std.math.pow(f32, (value + 0.055) / 1.055, 2.4);
}

pub fn linearToSrgb(value: f32) f32 {
    return if (value <= 0.0031308) value * 12.92 else 1.055 * std.math.pow(f32, value, 1.0 / 2.4) - 0.055;
}

const testing = std.testing;

fn testChain(rgba: []const u8, width: u32, height: u32, color_space: ColorSpace) ![][]u8 {
    return generate(testing.allocator, rgba, width, height, color_space);
}

fn freeChain(levels: [][]u8) void {
    for (levels) |level| testing.allocator.free(level);
    testing.allocator.free(levels);
}

test "levelCount counts down to 1x1 along the longer side" {
    try testing.expectEqual(@as(u32, 1), levelCount(1, 1));
    try testing.expectEqual(@as(u32, 3), levelCount(5, 3));
    try testing.expectEqual(@as(u32, 9), levelCount(256, 7));
}

test "the chain halves each side, rounding down, to 1x1" {
    const rgba: [5 * 3 * 4]u8 = @splat(255);
    const levels = try testChain(&rgba, 5, 3, .srgb);
    defer freeChain(levels);
    try testing.expectEqual(@as(usize, 3), levels.len);
    try testing.expectEqual(@as(usize, 5 * 3 * 4), levels[0].len);
    try testing.expectEqual(@as(usize, 2 * 1 * 4), levels[1].len);
    try testing.expectEqual(@as(usize, 1 * 1 * 4), levels[2].len);
}

test "a flat image stays exactly the same colour at every level" {
    for ([_]ColorSpace{ .srgb, .linear }) |color_space| {
        var rgba: [7 * 5 * 4]u8 = undefined;
        for (0..35) |i| rgba[i * 4 ..][0..4].* = .{ 37, 140, 222, 201 };
        const levels = try testChain(&rgba, 7, 5, color_space);
        defer freeChain(levels);
        for (levels) |level| {
            for (0..level.len / 4) |i| try testing.expectEqual([4]u8{ 37, 140, 222, 201 }, level[i * 4 ..][0..4].*);
        }
    }
}

test "sRGB averages in linear light, data images as stored" {
    const rgba = [_]u8{ 0, 0, 0, 255, 255, 255, 255, 255 };
    const srgb = try testChain(&rgba, 2, 1, .srgb);
    defer freeChain(srgb);
    // Half of full intensity is sRGB 188, not the 128 a byte average gives.
    try testing.expectEqual([4]u8{ 188, 188, 188, 255 }, srgb[1][0..4].*);
    const linear = try testChain(&rgba, 2, 1, .linear);
    defer freeChain(linear);
    try testing.expectEqual([4]u8{ 128, 128, 128, 255 }, linear[1][0..4].*);
}

test "transparent texels do not darken colour, and keep their own" {
    const edge = [_]u8{ 255, 0, 0, 255, 0, 0, 0, 0 };
    const levels = try testChain(&edge, 2, 1, .srgb);
    defer freeChain(levels);
    try testing.expectEqual([4]u8{ 255, 0, 0, 128 }, levels[1][0..4].*);

    const clear = [_]u8{ 0, 255, 0, 0, 0, 255, 0, 0 };
    const clear_levels = try testChain(&clear, 2, 1, .srgb);
    defer freeChain(clear_levels);
    try testing.expectEqual([4]u8{ 0, 255, 0, 0 }, clear_levels[1][0..4].*);
}

test "an odd side weighs all three texels it covers equally" {
    const rgba = [_]u8{ 0, 0, 0, 0, 90, 90, 90, 90, 180, 180, 180, 180 };
    const levels = try testChain(&rgba, 3, 1, .linear);
    defer freeChain(levels);
    try testing.expectEqual(@as(usize, 2), levels.len);
    try testing.expectEqual([4]u8{ 90, 90, 90, 90 }, levels[1][0..4].*);
}
