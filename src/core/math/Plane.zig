//! Plane as plain `f32` data, in the `dot(normal, p) + d = 0` form.

const std = @import("std");
const Vec3 = @import("Vec3.zig").Vec3;

/// Oriented plane: points `p` with `dot(normal, p) + d == 0`. `normal` is
/// unit length when the plane comes from our constructors.
pub const Plane = extern struct {
    normal: Vec3,
    d: f32,

    /// Which side of a plane a point lies on.
    pub const Side = enum {
        /// The side `normal` points to.
        front,
        /// The opposite side.
        back,
        /// Within `coplanar_epsilon` of the surface.
        on,
    };

    /// Points within this distance of the surface count as `on`.
    pub const coplanar_epsilon: f32 = 1e-4;

    /// Triangles whose edge angle falls below this (squared sine) count as
    /// collinear in `fromPoints`.
    const min_edge_sin_sq: f32 = 1e-8;

    /// Plane through `point` with (any nonzero) `normal`, normalized here.
    /// Degenerate (zero) normals yield a zero normal and `d = 0`.
    pub fn fromNormalPoint(normal: Vec3, point: Vec3) Plane {
        const n = normal.normalized();
        return .{ .normal = n, .d = -Vec3.dot(n, point) };
    }

    /// Plane through three points, `normal` following the right-hand rule
    /// about `a -> b -> c`; null when the points are (near-)collinear,
    /// judged relative to the edge lengths.
    pub fn fromPoints(a: Vec3, b: Vec3, c: Vec3) ?Plane {
        const ab = b.sub(a);
        const ac = c.sub(a);
        const n = Vec3.cross(ab, ac);
        // Zero-length edges give 0 <= 0 here and are rejected too.
        if (n.lengthSq() <= min_edge_sin_sq * ab.lengthSq() * ac.lengthSq()) return null;
        // `normalized()`'s absolute cutoff would zero tiny-but-valid normals.
        const inv_len = 1.0 / @sqrt(n.lengthSq());
        const normal = n.scale(inv_len);
        return .{ .normal = normal, .d = -Vec3.dot(normal, a) };
    }

    /// Signed distance: positive on the `normal` side, in world units.
    pub fn distanceTo(p: Plane, point: Vec3) f32 {
        return Vec3.dot(p.normal, point) + p.d;
    }

    /// Side classification with `coplanar_epsilon` slop.
    pub fn sideOf(p: Plane, point: Vec3) Side {
        const dist = p.distanceTo(point);
        if (dist > coplanar_epsilon) return .front;
        if (dist < -coplanar_epsilon) return .back;
        return .on;
    }
};

test "Plane fromPoints orients by the right-hand rule" {
    const p = Plane.fromPoints(
        .{ .x = 0, .y = 0, .z = 0 },
        .{ .x = 1, .y = 0, .z = 0 },
        .{ .x = 0, .y = 1, .z = 0 },
    ).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.normal.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.normal.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), p.normal.z, 1e-6);
    try std.testing.expectEqual(Plane.Side.front, p.sideOf(.{ .x = 0, .y = 0, .z = 1 }));
    try std.testing.expectEqual(Plane.Side.back, p.sideOf(.{ .x = 0, .y = 0, .z = -1 }));
    try std.testing.expectEqual(Plane.Side.on, p.sideOf(.{ .x = 0.5, .y = 0.5, .z = 0 }));
}

test "Plane fromPoints rejects collinear points" {
    const a = Vec3{ .x = 0, .y = 0, .z = 0 };
    const b = Vec3{ .x = 1, .y = 0, .z = 0 };
    try std.testing.expect(Plane.fromPoints(a, b, a) == null);
    try std.testing.expect(Plane.fromPoints(a, b, .{ .x = 2, .y = 0, .z = 0 }) == null);
}

test "Plane fromPoints accepts small valid triangles" {
    const p = Plane.fromPoints(
        .{ .x = 0, .y = 0, .z = 0 },
        .{ .x = 0.001, .y = 0, .z = 0 },
        .{ .x = 0, .y = 0.001, .z = 0 },
    ).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1), p.normal.z, 1e-6);
    try std.testing.expectEqual(Plane.Side.front, p.sideOf(.{ .x = 0, .y = 0, .z = 0.5 }));
}

test "Plane fromPoints keeps tiny valid triangles unit-length" {
    const p = Plane.fromPoints(
        Vec3.zero,
        .{ .x = 1e-5, .y = 0, .z = 0 },
        .{ .x = 0, .y = 1e-5, .z = 0 },
    ).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1), p.normal.z, 1e-6);
}

test "Plane fromNormalPoint normalizes its normal" {
    const a = Plane.fromNormalPoint(.{ .x = 0, .y = 0, .z = 2 }, .{ .x = 0, .y = 0, .z = 3 });
    const b = Plane.fromNormalPoint(.{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 0, .z = 3 });
    try std.testing.expectApproxEqAbs(a.normal.z, b.normal.z, 1e-6);
    try std.testing.expectApproxEqAbs(a.d, b.d, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), a.distanceTo(.{ .x = 7, .y = -8, .z = 3 }), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -4), a.distanceTo(.{ .x = 0, .y = 0, .z = -1 }), 1e-6);
}
