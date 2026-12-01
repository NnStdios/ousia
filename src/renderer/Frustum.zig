//! The part of the world a camera can see, as planes facing inward, for
//! skipping boxes that cannot show up on screen. Plain data; copy freely.

const std = @import("std");
const math = @import("core").math;
const Aabb = math.Aabb;
const Mat4 = math.Mat4;
const Plane = math.Plane;
const Vec3 = math.Vec3;

/// Build with `fromViewProjection`.
pub const Frustum = @This();

/// Left, right, bottom, top, near; each normal points into the visible side.
/// There is no far plane: `Mat4.perspective` has none.
planes: [5]Plane,

/// The frustum of `view_projection` (world to clip space, row vectors,
/// as `Mat4.perspective` builds it: reverse depth, visible depth 0..1).
pub fn fromViewProjection(view_projection: Mat4) Frustum {
    const x = column(view_projection, 0);
    const y = column(view_projection, 1);
    const z = column(view_projection, 2);
    const w = column(view_projection, 3);
    return .{
        .planes = .{
            plane(w + x),
            plane(w - x),
            plane(w + y),
            plane(w - y),
            // Reverse depth puts the near plane at depth 1: z <= w.
            plane(w - z),
        },
    };
}

/// Whether any of `box` may be visible. Conservative: a box near a corner
/// of the frustum can pass while lying just outside it.
pub fn intersects(frustum: Frustum, box: Aabb) bool {
    for (frustum.planes) |p| {
        const farthest_inside: Vec3 = .{
            .x = if (p.normal.x >= 0) box.max.x else box.min.x,
            .y = if (p.normal.y >= 0) box.max.y else box.min.y,
            .z = if (p.normal.z >= 0) box.max.z else box.min.z,
        };
        if (p.distanceTo(farthest_inside) < 0) return false;
    }
    return true;
}

/// Column `index` of `m`: how clip component `index` depends on x, y, z, and 1.
fn column(m: Mat4, index: usize) @Vector(4, f32) {
    return .{ m.m[index], m.m[4 + index], m.m[8 + index], m.m[12 + index] };
}

/// The plane `dot(c.xyz, p) + c.w >= 0`, scaled so distances are in metres.
fn plane(c: @Vector(4, f32)) Plane {
    const normal: Vec3 = .{ .x = c[0], .y = c[1], .z = c[2] };
    const length = normal.length();
    return .{ .normal = normal.scale(1 / length), .d = c[3] / length };
}

const testing = std.testing;
const near = 0.05;

/// Looking down +Z from the origin, 90 deg vertically, square.
fn forwardFrustum() Frustum {
    const view = Mat4.lookTo(Vec3.zero, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 });
    return fromViewProjection(view.mul(.perspective(std.math.pi / 2.0, 1, near)));
}

fn cube(center: Vec3, half: f32) Aabb {
    return .fromCenterHalf(center, .{ .x = half, .y = half, .z = half });
}

test "boxes ahead are visible, boxes behind or beside the view are not" {
    const frustum = forwardFrustum();
    try testing.expect(frustum.intersects(cube(.{ .x = 0, .y = 0, .z = 10 }, 1)));
    try testing.expect(!frustum.intersects(cube(.{ .x = 0, .y = 0, .z = -10 }, 1)));
    try testing.expect(!frustum.intersects(cube(.{ .x = 30, .y = 0, .z = 10 }, 1)));
    try testing.expect(!frustum.intersects(cube(.{ .x = 0, .y = -30, .z = 10 }, 1)));
}

test "a box straddling or touching a side plane is visible" {
    const frustum = forwardFrustum();
    // At 90 deg the right plane is x = z.
    try testing.expect(frustum.intersects(cube(.{ .x = 10, .y = 0, .z = 10 }, 0.5)));
    try testing.expect(frustum.intersects(.{ .min = .{ .x = 10, .y = -1, .z = 9 }, .max = .{ .x = 11, .y = 1, .z = 10 } }));
    try testing.expect(!frustum.intersects(.{ .min = .{ .x = 10.1, .y = -1, .z = 9 }, .max = .{ .x = 11, .y = 1, .z = 10 } }));
}

test "there is no far plane" {
    try testing.expect(forwardFrustum().intersects(cube(.{ .x = 0, .y = 0, .z = 1e6 }, 1)));
}

test "a box closer than the near plane is culled, one enclosing the camera is not" {
    const frustum = forwardFrustum();
    try testing.expect(!frustum.intersects(.{ .min = .{ .x = -1, .y = -1, .z = 0.01 }, .max = .{ .x = 1, .y = 1, .z = 0.04 } }));
    try testing.expect(frustum.intersects(cube(Vec3.zero, 100)));
}

test "a wide field of view sees almost sideways" {
    const view = Mat4.lookTo(Vec3.zero, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 });
    const frustum = fromViewProjection(view.mul(.perspective(2.8, 2, near)));
    try testing.expect(frustum.intersects(cube(.{ .x = 10, .y = 0, .z = 1 }, 0.5)));
    try testing.expect(!frustum.intersects(cube(.{ .x = 10, .y = 0, .z = -2 }, 0.5)));
}

test "a turned and moved camera culls in world space" {
    const eye: Vec3 = .{ .x = 5, .y = 2, .z = 5 };
    const view = Mat4.lookTo(eye, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 });
    const frustum = fromViewProjection(view.mul(.perspective(std.math.pi / 2.0, 1, near)));
    try testing.expect(frustum.intersects(cube(.{ .x = 15, .y = 2, .z = 5 }, 1)));
    try testing.expect(!frustum.intersects(cube(.{ .x = 5, .y = 2, .z = 15 }, 1)));
    try testing.expect(!frustum.intersects(cube(.{ .x = -5, .y = 2, .z = 5 }, 1)));
}
