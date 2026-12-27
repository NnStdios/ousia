//! Shading fewer, larger fragments away from one direction, as where a
//! headset's lenses blur anyway. Edges of things stay as sharp as they were.

const std = @import("std");
const core = @import("core");

const Vec3 = core.math.Vec3;

/// Plain data, for `Frame.ScenePass.coarse`. Only a renderer made on a
/// `VulkanHost` does it, and only where the GPU can; elsewhere it changes nothing.
pub const CoarseShading = @This();

/// The middle of what is shaded for every pixel, in the camera's space, of length one.
middle: Vec3 = .{ .x = 0, .y = 0, .z = 1 },
/// What the camera sees to each side and up, as tangents.
tangents: [2]f32,
/// Farther than this many degrees from the middle, 2x2 pixels are shaded as one.
half_degrees: f32,
/// Farther than this, 4x4.
quarter_degrees: f32,

/// How many times fragments double in size `at` a point of the target, in
/// fractions of its width and height from the top left.
pub fn doublings(coarse: CoarseShading, at: [2]f32) u2 {
    const ray: Vec3 = .{
        .x = (2 * at[0] - 1) * coarse.tangents[0],
        .y = (1 - 2 * at[1]) * coarse.tangents[1],
        .z = 1,
    };
    const cosine = ray.dot(coarse.middle) / ray.length();
    if (cosine < @cos(std.math.degreesToRadians(coarse.quarter_degrees))) return 2;
    if (cosine < @cos(std.math.degreesToRadians(coarse.half_degrees))) return 1;
    return 0;
}

test "fragments grow away from the middle, wherever the camera looks" {
    const ahead: CoarseShading = .{ .tangents = .{ 1, 1 }, .half_degrees = 30, .quarter_degrees = 46 };
    try std.testing.expectEqual(0, ahead.doublings(.{ 0.5, 0.5 }));
    try std.testing.expectEqual(1, ahead.doublings(.{ 0, 0.5 }));
    try std.testing.expectEqual(2, ahead.doublings(.{ 1, 1 }));
    var up_left = ahead;
    up_left.middle = (Vec3{ .x = -1, .y = 1, .z = 1 }).scale(1.0 / @sqrt(3.0));
    try std.testing.expectEqual(0, up_left.doublings(.{ 0, 0 }));
    try std.testing.expectEqual(2, up_left.doublings(.{ 1, 1 }));
}
