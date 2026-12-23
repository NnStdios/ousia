//! Pixels of a target, from `x0, y0` up to but not including `x1, y1`: what
//! something drawn into it may cover.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;

/// Plain data.
pub const PixelRect = @This();

x0: i32 = 0,
y0: i32 = 0,
x1: i32 = 0,
y1: i32 = 0,

pub const empty: PixelRect = .{};

pub fn isEmpty(rect: PixelRect) bool {
    return rect.x1 <= rect.x0 or rect.y1 <= rect.y0;
}

/// The smallest rectangle holding both.
pub fn merged(a: PixelRect, b: PixelRect) PixelRect {
    if (a.isEmpty()) return b;
    if (b.isEmpty()) return a;
    return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
}

/// All of `extent`.
pub fn whole(extent: vk.Extent2D) PixelRect {
    return .{ .x1 = @intCast(extent.width), .y1 = @intCast(extent.height) };
}

/// What of it is inside `extent`.
pub fn clamped(rect: PixelRect, extent: vk.Extent2D) PixelRect {
    return .{
        .x0 = std.math.clamp(rect.x0, 0, @as(i32, @intCast(extent.width))),
        .y0 = std.math.clamp(rect.y0, 0, @as(i32, @intCast(extent.height))),
        .x1 = std.math.clamp(rect.x1, 0, @as(i32, @intCast(extent.width))),
        .y1 = std.math.clamp(rect.y1, 0, @as(i32, @intCast(extent.height))),
    };
}

/// As Vulkan has it; it must be inside its target.
pub fn area(rect: PixelRect) vk.Rect2D {
    return .{
        .offset = .{ .x = rect.x0, .y = rect.y0 },
        .extent = .{ .width = @intCast(rect.x1 - rect.x0), .height = @intCast(rect.y1 - rect.y0) },
    };
}

/// The pixels of a target that `box`, placed by `transform`, may cover as
/// `view_projection` sees it drawn into `viewport`; all of `extent` when
/// part of it is behind the camera.
pub fn of(box: Aabb, transform: Mat4, view_projection: Mat4, viewport: vk.Viewport, extent: vk.Extent2D) PixelRect {
    const clip_from_object = transform.mul(view_projection);
    var low: [2]f32 = .{ std.math.inf(f32), std.math.inf(f32) };
    var high: [2]f32 = .{ -std.math.inf(f32), -std.math.inf(f32) };
    for (0..8) |corner| {
        const p: Vec3 = .{
            .x = if (corner & 1 == 0) box.min.x else box.max.x,
            .y = if (corner & 2 == 0) box.min.y else box.max.y,
            .z = if (corner & 4 == 0) box.min.z else box.max.z,
        };
        const clip = clip_from_object.transformPoint4(p);
        if (clip[3] <= 1e-4) return .whole(extent);
        const pixel = [2]f32{
            viewport.x + (clip[0] / clip[3] + 1) * 0.5 * viewport.width,
            viewport.y + (clip[1] / clip[3] + 1) * 0.5 * viewport.height,
        };
        for (0..2) |axis| {
            low[axis] = @min(low[axis], pixel[axis]);
            high[axis] = @max(high[axis], pixel[axis]);
        }
    }
    // A pixel more, for the edge pixels a triangle touches but whose centre it misses.
    const grown: PixelRect = .{
        .x0 = @intFromFloat(@max(@floor(low[0]) - 1, -1)),
        .y0 = @intFromFloat(@max(@floor(low[1]) - 1, -1)),
        .x1 = @intFromFloat(@min(@ceil(high[0]) + 1, @as(f32, @floatFromInt(extent.width)) + 1)),
        .y1 = @intFromFloat(@min(@ceil(high[1]) + 1, @as(f32, @floatFromInt(extent.height)) + 1)),
    };
    return grown.clamped(extent);
}

const testing = std.testing;

test "a box's rect covers its corners on screen, a pixel more, inside the target" {
    const view: Mat4 = .lookTo(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 });
    const view_projection = view.mul(.perspective(std.math.pi / 2.0, 1, 0.1));
    // Flipped, as scenes are drawn.
    const viewport: vk.Viewport = .{ .x = 0, .y = 100, .width = 100, .height = -100, .min_depth = 0, .max_depth = 1 };
    const extent: vk.Extent2D = .{ .width = 100, .height = 100 };
    const box: Aabb = .{ .min = .{ .x = -1, .y = -1, .z = 4 }, .max = .{ .x = 1, .y = 1, .z = 4 } };
    const rect = of(box, .identity, view_projection, viewport, extent);
    try testing.expectEqual(PixelRect{ .x0 = 36, .y0 = 36, .x1 = 64, .y1 = 64 }, rect);
    const off_side: Aabb = .{ .min = .{ .x = 3, .y = -1, .z = 4 }, .max = .{ .x = 9, .y = 1, .z = 4 } };
    try testing.expectEqual(100, of(off_side, .identity, view_projection, viewport, extent).x1);
    const around: Aabb = .{ .min = .{ .x = -1, .y = -1, .z = -1 }, .max = .{ .x = 1, .y = 1, .z = 1 } };
    try testing.expectEqual(PixelRect.whole(extent), of(around, .identity, view_projection, viewport, extent));
}

test "merging with an empty rect keeps the other" {
    const rect: PixelRect = .{ .x0 = 1, .y0 = 2, .x1 = 3, .y1 = 4 };
    try testing.expectEqual(rect, PixelRect.empty.merged(rect));
    try testing.expectEqual(PixelRect{ .x0 = 0, .y0 = 0, .x1 = 3, .y1 = 6 }, rect.merged(.{ .x1 = 2, .y1 = 6 }));
}
