//! Rotation as plain `f32` data; quaternion math routes through zmath.

const std = @import("std");
const zm = @import("zmath");
const Vec3 = @import("Vec3.zig").Vec3;

/// Unit quaternion `(x, y, z, w)` with plain `f32` fields and C layout. All
/// math routes through zmath, so constructors normalize their inputs.
pub const Quat = extern struct {
    x: f32,
    y: f32,
    z: f32,
    w: f32,

    /// No rotation.
    pub const identity: Quat = .{ .x = 0, .y = 0, .z = 0, .w = 1 };

    /// Rotation of `radians` about `axis` (any nonzero length).
    pub fn fromAxisAngle(axis: Vec3, radians: f32) Quat {
        return fromF32x4(zm.quatFromAxisAngle(axis.toF32x4(), radians));
    }

    /// Composition that applies `a` first, then `b`. Repeated composition
    /// drifts from unit length; renormalize with `normalized` when
    /// compounding often.
    pub fn mul(a: Quat, b: Quat) Quat {
        return fromF32x4(zm.qmul(a.toF32x4(), b.toF32x4()));
    }

    /// Unit-length copy. Assumes a nonzero quaternion: zmath divides by the
    /// length, so a zero quaternion yields NaN.
    pub fn normalized(q: Quat) Quat {
        return fromF32x4(zm.normalize4(q.toF32x4()));
    }

    /// The opposite rotation of a unit quaternion.
    pub fn conjugate(q: Quat) Quat {
        return .{ .x = -q.x, .y = -q.y, .z = -q.z, .w = q.w };
    }

    /// Rotation applied to `v`.
    pub fn rotate(q: Quat, v: Vec3) Vec3 {
        return Vec3.fromF32x4(zm.rotate(q.toF32x4(), v.toF32x4()));
    }

    /// The rotation `t` (0..1) of the way from `a` to `b` along the shorter
    /// arc, at constant angular speed. Both must be unit length.
    pub fn slerp(a: Quat, b: Quat, t: f32) Quat {
        return fromF32x4(zm.slerp(a.toF32x4(), b.toF32x4(), t)).normalized();
    }

    /// zmath form `(x, y, z, w)`.
    pub fn toF32x4(q: Quat) zm.F32x4 {
        return zm.f32x4(q.x, q.y, q.z, q.w);
    }

    /// From a zmath quaternion `(x, y, z, w)`.
    pub fn fromF32x4(s: zm.F32x4) Quat {
        return .{ .x = s[0], .y = s[1], .z = s[2], .w = s[3] };
    }
};

test "Quat round trips through zmath" {
    const q = Quat{ .x = 0.4, .y = -0.3, .z = 0.2, .w = 0.8 };
    const rt = Quat.fromF32x4(q.toF32x4());
    try std.testing.expectEqual(q.x, rt.x);
    try std.testing.expectEqual(q.y, rt.y);
    try std.testing.expectEqual(q.z, rt.z);
    try std.testing.expectEqual(q.w, rt.w);
}

test "Quat identity rotates nothing" {
    const v = Vec3{ .x = 1, .y = 2, .z = 3 };
    const r = Quat.identity.rotate(v);
    try std.testing.expectApproxEqAbs(v.x, r.x, 1e-6);
    try std.testing.expectApproxEqAbs(v.y, r.y, 1e-6);
    try std.testing.expectApproxEqAbs(v.z, r.z, 1e-6);
}

test "Quat quarter turn about z maps +x to +y" {
    const q = Quat.fromAxisAngle(.{ .x = 0, .y = 0, .z = 1 }, std.math.pi / 2.0);
    const r = q.rotate(.{ .x = 1, .y = 0, .z = 0 });
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), r.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.z, 1e-6);
}

test "Quat positive yaw about +Y maps +Z toward +X" {
    const q = Quat.fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, std.math.pi / 2.0);
    const r = q.rotate(.{ .x = 0, .y = 0, .z = 1 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), r.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.z, 1e-6);
}

test "Quat pitch up about -X maps +Z toward +Y" {
    const q = Quat.fromAxisAngle(.{ .x = -1, .y = 0, .z = 0 }, std.math.pi / 2.0);
    const r = q.rotate(.{ .x = 0, .y = 0, .z = 1 });
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), r.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.z, 1e-6);
}

test "Quat mul applies a then b" {
    const a = Quat.fromAxisAngle(.{ .x = 0, .y = 0, .z = 1 }, std.math.pi / 2.0);
    const b = Quat.fromAxisAngle(.{ .x = 1, .y = 0, .z = 0 }, std.math.pi / 2.0);
    const v = Vec3{ .x = 1, .y = 0, .z = 0 };

    const ab = Quat.mul(a, b).rotate(v);
    try std.testing.expectApproxEqAbs(@as(f32, 0), ab.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), ab.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), ab.z, 1e-6);

    const ba = Quat.mul(b, a).rotate(v);
    try std.testing.expectApproxEqAbs(@as(f32, 0), ba.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), ba.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), ba.z, 1e-6);
}

test "slerp takes the shorter arc, whichever sign the quaternion has" {
    const up: Vec3 = .{ .x = 0, .y = 1, .z = 0 };
    const start = Quat.identity;
    const end = Quat.fromAxisAngle(up, std.math.pi / 2.0);
    const negated: Quat = .{ .x = -end.x, .y = -end.y, .z = -end.z, .w = -end.w };
    const expected = Quat.fromAxisAngle(up, std.math.pi / 4.0);
    for ([_]Quat{ end, negated }) |target| {
        const halfway = start.slerp(target, 0.5);
        try std.testing.expectApproxEqAbs(expected.y, halfway.y, 1e-5);
        try std.testing.expectApproxEqAbs(expected.w, halfway.w, 1e-5);
    }
}

test "slerp between nearly equal rotations stays finite and unit length" {
    const q = Quat.fromAxisAngle(.{ .x = 1, .y = 0, .z = 0 }, 0.7);
    const result = q.slerp(q, 0.5);
    try std.testing.expectApproxEqAbs(q.x, result.x, 1e-5);
    try std.testing.expectApproxEqAbs(q.w, result.w, 1e-5);
}
