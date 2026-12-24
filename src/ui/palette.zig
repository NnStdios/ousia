//! The colours `Theme` is made of: Krystallos, after kosm's theme of that
//! name. Linear RGB, as everything the renderer takes.

const std = @import("std");
const Color = @import("renderer").DrawList.Color;

pub const black = fromHex(0x041c26);
pub const white = fromHex(0xa3c5cc);
pub const red = fromHex(0x993d48);
pub const orange = fromHex(0x995b2e);
pub const cyan = fromHex(0x2e9990);
pub const blue = fromHex(0x2e8799);

/// `rgb`, 0xRRGGBB in sRGB as colours are usually written, opaque.
pub fn fromHex(comptime rgb: u24) Color {
    @setEvalBranchQuota(10_000);
    return comptime .{ linear(rgb >> 16), linear(rgb >> 8 & 0xff), linear(rgb & 0xff), 1 };
}

fn linear(byte: u8) f32 {
    const encoded = @as(f32, @floatFromInt(byte)) / 255;
    return if (encoded <= 0.04045) encoded / 12.92 else std.math.pow(f32, (encoded + 0.055) / 1.055, 2.4);
}

/// The colour `share` (0 to 1) of the way from `from` to `to`.
pub fn mix(from: Color, to: Color, share: f32) Color {
    var mixed: Color = undefined;
    for (&mixed, from, to) |*out, a, b| out.* = a + (b - a) * share;
    return mixed;
}

/// `color` with another opacity.
pub fn withAlpha(color: Color, alpha: f32) Color {
    return .{ color[0], color[1], color[2], alpha };
}

/// How far apart two opaque colours are in brightness, 1 to 21, as WCAG 2
/// measures whether text can be read: 4.5 and up is enough for small text.
pub fn contrast(a: Color, b: Color) f32 {
    const first = luminance(a) + 0.05;
    const second = luminance(b) + 0.05;
    return @max(first, second) / @min(first, second);
}

fn luminance(color: Color) f32 {
    return 0.2126 * color[0] + 0.7152 * color[1] + 0.0722 * color[2];
}

test "a hex colour becomes linear, and contrast is WCAG's" {
    try std.testing.expectApproxEqAbs(1, fromHex(0xffffff)[0], 1e-6);
    try std.testing.expectApproxEqAbs(0.21586, fromHex(0x800000)[0], 1e-4);
    try std.testing.expectApproxEqAbs(21, contrast(fromHex(0xffffff), fromHex(0)), 1e-3);
}
