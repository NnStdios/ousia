//! Linear HDR colour in four bytes: nine bits each for red, green, and blue,
//! and five for the exponent they share (Vulkan's `E5B9G9R9_UFLOAT_PACK32`).

const std = @import("std");

const mantissa_bits = 9;
const mantissa_max = (1 << mantissa_bits) - 1;
const bias = 15;
const exponent_max = 31;
/// The brightest it holds.
pub const value_max: f32 = @as(f32, mantissa_max) / (1 << mantissa_bits) * (1 << (exponent_max - bias));

/// The nearest to `color`; what is no number or below 0 becomes 0.
pub fn pack(color: [3]f32) u32 {
    var held: [3]f32 = undefined;
    for (&held, color) |*to, value| to.* = if (value > 0) @min(value, value_max) else 0;
    const most = @max(held[0], held[1], held[2]);
    if (most == 0) return 0;
    var exponent: i32 = @max(-bias - 1, std.math.ilogb(most)) + 1 + bias;
    // Rounding up may take one bit more.
    if (@round(most / unit(exponent)) > mantissa_max) exponent += 1;
    var bits = @as(u32, @intCast(exponent)) << 3 * mantissa_bits;
    for (held, 0..) |value, i| bits |= @as(u32, @intFromFloat(@round(value / unit(exponent)))) << @intCast(i * mantissa_bits);
    return bits;
}

pub fn unpack(bits: u32) [3]f32 {
    var color: [3]f32 = undefined;
    for (&color, 0..) |*to, i| to.* = @as(f32, @floatFromInt(bits >> @intCast(i * mantissa_bits) & mantissa_max)) * unit(@intCast(bits >> 3 * mantissa_bits));
    return color;
}

/// What the lowest bit of a colour is worth.
fn unit(exponent: i32) f32 {
    return std.math.ldexp(@as(f32, 1), exponent - bias - mantissa_bits);
}

const testing = std.testing;

test "colours come back within a share of their brightest part, however bright or dark" {
    for ([_][3]f32{ .{ 1, 0.5, 0.25 }, .{ 0.9995, 0.9995, 0.1 }, .{ 40, 41, 3 }, .{ 0.001, 0.0011, 0.0004 }, .{ value_max, 1, 0 }, .{ 0.03, 0.031, 0.015 } }) |color| {
        const back = unpack(pack(color));
        const most = @max(color[0], color[1], color[2]);
        for (color, back) |want, got| try testing.expectApproxEqAbs(want, got, most / 511);
    }
}

test "what it cannot hold becomes the nearest it can" {
    try testing.expectEqual(0, pack(.{ 0, 0, 0 }));
    try testing.expectEqual(0, pack(.{ -1, std.math.nan(f32), 1e-20 }));
    const bright = unpack(pack(.{ 1e9, std.math.inf(f32), 0 }));
    try testing.expectEqual([3]f32{ value_max, value_max, 0 }, bright);
    // As Vulkan has it: 1 is 256 of 512 with an exponent of 16.
    try testing.expectEqual(256 | 256 << 9 | 256 << 18 | 16 << 27, pack(.{ 1, 1, 1 }));
}
