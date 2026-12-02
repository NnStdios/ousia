//! 4x4 transform as plain `f32` data in zmath's row-major order; matrix math
//! routes through zmath.

const std = @import("std");
const zm = @import("zmath");
const Quat = @import("Quat.zig").Quat;
const Vec3 = @import("Vec3.zig").Vec3;

/// 4x4 matrix with plain `f32` fields and C layout, laid out
/// `m[row * 4 + col]` - the same order as `zmath.matToArr`. Points transform
/// as `p' = p * M` (`transformPoint`), translation lives in row 3, and
/// `mul(a, b)` applies `a` first, then `b`.
pub const Mat4 = extern struct {
    m: [16]f32,

    /// No-op transform.
    pub const identity: Mat4 = .{ .m = .{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    } };

    /// Translation by `v`.
    pub fn fromTranslation(v: Vec3) Mat4 {
        return fromZmath(zm.translation(v.x, v.y, v.z));
    }

    /// Non-uniform scale by `v`.
    pub fn fromScale(v: Vec3) Mat4 {
        return fromZmath(zm.scaling(v.x, v.y, v.z));
    }

    /// Rotation `q`.
    pub fn fromQuat(q: Quat) Mat4 {
        return fromZmath(zm.quatToMat(q.toF32x4()));
    }

    /// Orthographic projection for a +Y-up clip space with depth 0..1: x maps
    /// `left..right` to -1..1, y maps `top..bottom` to 1..-1, and z maps
    /// `near..far` to 0..1. `near` and `far` must differ.
    pub fn orthographic(left: f32, right: f32, top: f32, bottom: f32, near: f32, far: f32) Mat4 {
        return fromZmath(zm.orthographicOffCenterLh(left, right, top, bottom, near, far));
    }

    /// Perspective projection with reverse depth and no far plane, for a
    /// +Y-up clip space: depth is `near / z`, 1 at `near` falling toward 0
    /// with distance, which keeps float depth precise far away. Depth tests
    /// pass on greater values and depth clears to 0. `fov_y` is the full
    /// vertical field of view in radians; `aspect` is width over height.
    pub fn perspective(fov_y: f32, aspect: f32, near: f32) Mat4 {
        std.debug.assert(fov_y > 0 and fov_y < std.math.pi and aspect > 0 and near > 0);
        const y_scale = 1 / @tan(fov_y / 2);
        return .{ .m = .{
            y_scale / aspect, 0,       0,    0,
            0,                y_scale, 0,    0,
            0,                0,       0,    1,
            0,                0,       near, 0,
        } };
    }

    /// The view from `eye` looking along `direction`, with `up` (not
    /// parallel to `direction`) toward the top of the screen: world points
    /// map to view space with +X right, +Y up, and +Z forward.
    pub fn lookTo(eye: Vec3, direction: Vec3, up: Vec3) Mat4 {
        return fromZmath(zm.lookToLh(eye.toF32x4(), direction.toF32x4(), up.toF32x4()));
    }

    /// Composition that applies `a` first, then `b`.
    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        return fromZmath(zm.mul(a.toZmath(), b.toZmath()));
    }

    /// Transposed copy.
    pub fn transpose(m: Mat4) Mat4 {
        return fromZmath(zm.transpose(m.toZmath()));
    }

    /// Inverse, or null when `m` is singular: zero or non-finite
    /// determinant, or a non-finite result. Small but valid scales invert
    /// fine; a tiny-but-nonzero determinant inverts to large values instead
    /// of returning null.
    pub fn invert(m: Mat4) ?Mat4 {
        var det: zm.F32x4 = undefined;
        const inv = zm.inverseDet(m.toZmath(), &det);
        if (det[0] == 0 or !std.math.isFinite(det[0])) return null;
        const inv_arr = zm.matToArr(inv);
        for (inv_arr) |v| {
            if (!std.math.isFinite(v)) return null;
        }
        return .{ .m = inv_arr };
    }

    /// Transforms a point: translation applies.
    pub fn transformPoint(m: Mat4, p: Vec3) Vec3 {
        const r = zm.mul(zm.f32x4(p.x, p.y, p.z, 1.0), m.toZmath());
        return Vec3.fromF32x4(r);
    }

    /// Transforms a point into homogeneous coordinates, as a projection
    /// does: x, y, z, and w, not yet divided by w.
    pub fn transformPoint4(m: Mat4, p: Vec3) [4]f32 {
        return zm.mul(zm.f32x4(p.x, p.y, p.z, 1.0), m.toZmath());
    }

    /// Transforms a direction: rotation and scale apply, translation does not.
    pub fn transformDir(m: Mat4, d: Vec3) Vec3 {
        const r = zm.mul(zm.f32x4(d.x, d.y, d.z, 0.0), m.toZmath());
        return Vec3.fromF32x4(r);
    }

    /// zmath form; same memory order.
    pub fn toZmath(m: Mat4) zm.Mat {
        return zm.matFromArr(m.m);
    }

    /// From a zmath matrix.
    pub fn fromZmath(z: zm.Mat) Mat4 {
        return .{ .m = zm.matToArr(z) };
    }
};

test "Mat4 round trips through zmath" {
    const m = Mat4.fromTranslation(.{ .x = 1, .y = 2, .z = 3 }).mul(Mat4.fromScale(.{ .x = 4, .y = 5, .z = 6 }));
    const rt = Mat4.fromZmath(m.toZmath());
    try std.testing.expectEqualSlices(f32, &m.m, &rt.m);
}

test "Mat4 translation moves points, not directions" {
    const t = Mat4.fromTranslation(.{ .x = 5, .y = 0, .z = 0 });
    const p = t.transformPoint(.{ .x = 1, .y = 2, .z = 3 });
    try std.testing.expectApproxEqAbs(@as(f32, 6), p.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), p.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3), p.z, 1e-6);
    const d = t.transformDir(.{ .x = 1, .y = 2, .z = 3 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), d.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), d.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3), d.z, 1e-6);
}

test "Mat4 translation occupies row 3" {
    const t = Mat4.fromTranslation(.{ .x = 1, .y = 2, .z = 3 });
    const want = [16]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        1, 2, 3, 1,
    };
    try std.testing.expectEqualSlices(f32, &want, &t.m);
}

test "Mat4 identity is the identity" {
    const t = Mat4.fromTranslation(.{ .x = 4, .y = -2, .z = 9 });
    const p = Vec3{ .x = 0.5, .y = 1.5, .z = -2.5 };
    const with_i = Mat4.mul(t, Mat4.identity).transformPoint(p);
    const direct = t.transformPoint(p);
    try std.testing.expectApproxEqAbs(direct.x, with_i.x, 1e-6);
    try std.testing.expectApproxEqAbs(direct.y, with_i.y, 1e-6);
    try std.testing.expectApproxEqAbs(direct.z, with_i.z, 1e-6);
}

test "Mat4 mul composes translations" {
    const a = Mat4.fromTranslation(.{ .x = 1, .y = 2, .z = 3 });
    const b = Mat4.fromTranslation(.{ .x = 10, .y = 20, .z = 30 });
    const p = Mat4.mul(a, b).transformPoint(Vec3.zero);
    try std.testing.expectApproxEqAbs(@as(f32, 11), p.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 22), p.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 33), p.z, 1e-6);
}

test "Mat4 fromQuat matches Quat rotate" {
    const q = Quat.fromAxisAngle(.{ .x = 1, .y = 2, .z = 3 }, 0.7).normalized();
    const v = Vec3{ .x = 0.3, .y = -0.7, .z = 1.1 };
    const r = Mat4.fromQuat(q).transformDir(v);
    const want = q.rotate(v);
    try std.testing.expectApproxEqAbs(want.x, r.x, 1e-5);
    try std.testing.expectApproxEqAbs(want.y, r.y, 1e-5);
    try std.testing.expectApproxEqAbs(want.z, r.z, 1e-5);
}

test "Mat4 orthographic maps a pixel rectangle with +Y down onto clip space" {
    const o = Mat4.orthographic(0, 800, 0, 600, 0, 1);
    const top_left = o.transformPoint(.{ .x = 0, .y = 0, .z = 0 });
    try std.testing.expectApproxEqAbs(@as(f32, -1), top_left.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), top_left.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), top_left.z, 1e-6);
    const bottom_right = o.transformPoint(.{ .x = 800, .y = 600, .z = 1 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), bottom_right.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -1), bottom_right.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), bottom_right.z, 1e-6);
    const center = o.transformPoint(.{ .x = 400, .y = 300, .z = 0.5 });
    try std.testing.expectApproxEqAbs(@as(f32, 0), center.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), center.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), center.z, 1e-6);
}

test "Mat4 invert undoes translation" {
    const t = Mat4.fromTranslation(.{ .x = 3, .y = -2, .z = 5 });
    const inv = t.invert().?;
    const p = inv.transformPoint(.{ .x = 4, .y = 4, .z = 4 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), p.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 6), p.y, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1), p.z, 1e-5);
}

test "Mat4 invert handles small but valid scales" {
    const s = Mat4.fromScale(.{ .x = 0.001, .y = 0.001, .z = 0.001 });
    const inv = s.invert().?;
    const p = inv.transformPoint(.{ .x = 0.001, .y = 0, .z = 0 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), p.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.z, 1e-4);
}

test "Mat4 invert of singular matrix is null" {
    const s = Mat4.fromScale(.{ .x = 2, .y = 0, .z = 2 });
    try std.testing.expect(s.invert() == null);
}

/// `p` (w = 1) times `m`, divided by the resulting w.
fn project(m: Mat4, p: Vec3) Vec3 {
    const r = zm.mul(zm.f32x4(p.x, p.y, p.z, 1.0), m.toZmath());
    return .{ .x = r[0] / r[3], .y = r[1] / r[3], .z = r[2] / r[3] };
}

test "Mat4 perspective puts near at depth 1, far toward 0, and +X right and +Y up" {
    const near = 0.05;
    const p = Mat4.perspective(std.math.pi / 2.0, 2, near);
    try std.testing.expectApproxEqAbs(@as(f32, 1), project(p, .{ .x = 0, .y = 0, .z = near }).z, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, near / 1000.0), project(p, .{ .x = 0, .y = 0, .z = 1000 }).z, 1e-9);
    const corner = project(p, .{ .x = 20, .y = 10, .z = 10 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), corner.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), corner.y, 1e-6);
}

test "Mat4 lookTo maps the eye to the origin and the view direction to +Z" {
    const eye: Vec3 = .{ .x = 1, .y = 2, .z = 3 };
    const v = Mat4.lookTo(eye, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 });
    const at_eye = v.transformPoint(eye);
    try std.testing.expectApproxEqAbs(@as(f32, 0), at_eye.length(), 1e-6);
    const ahead = v.transformPoint(.{ .x = 3, .y = 2, .z = 3 });
    try std.testing.expectApproxEqAbs(@as(f32, 2), ahead.z, 1e-6);
    // Facing +X with +Y up in a left-handed frame, -Z is to the right.
    const right = v.transformPoint(.{ .x = 1, .y = 2, .z = 2 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), right.x, 1e-6);
}
