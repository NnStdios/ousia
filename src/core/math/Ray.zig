//! Ray as plain `f32` data, plus its intersection tests.

const std = @import("std");
const Aabb = @import("Aabb.zig").Aabb;
const Plane = @import("Plane.zig").Plane;
const Vec3 = @import("Vec3.zig").Vec3;

/// Half-line from `origin` along unit-length `dir`; distances are in world
/// units. A zero `dir` violates the precondition and is caught by assert in
/// debug builds.
pub const Ray = extern struct {
    origin: Vec3,
    dir: Vec3,

    /// Entry/exit interval of a ray-box overlap; `t_enter <= 0` means the ray
    /// starts inside.
    pub const Hit = struct {
        t_enter: f32,
        t_exit: f32,
    };

    /// Components smaller than this count as zero for intersection tests.
    const parallel_epsilon: f32 = 1e-8;

    /// Point at distance `t` along the ray.
    pub fn at(r: Ray, t: f32) Vec3 {
        return r.origin.add(r.dir.scale(t));
    }

    /// Slab test against `b`: null when the ray misses or the box lies entirely
    /// behind the origin.
    pub fn intersectAabb(r: Ray, b: Aabb) ?Hit {
        std.debug.assert(r.dir.lengthSq() > 0);
        var t_enter: f32 = -std.math.inf(f32);
        var t_exit: f32 = std.math.inf(f32);

        inline for (.{ "x", "y", "z" }) |axis| {
            const o = @field(r.origin, axis);
            const d = @field(r.dir, axis);
            const slab_min = @field(b.min, axis);
            const slab_max = @field(b.max, axis);
            if (@abs(d) < parallel_epsilon) {
                if (o < slab_min or o > slab_max) return null;
            } else {
                const inv_d = 1.0 / d;
                var t0 = (slab_min - o) * inv_d;
                var t1 = (slab_max - o) * inv_d;
                if (t0 > t1) std.mem.swap(f32, &t0, &t1);
                t_enter = @max(t_enter, t0);
                t_exit = @min(t_exit, t1);
                if (t_enter > t_exit) return null;
            }
        }

        if (t_exit < 0) return null;
        return .{ .t_enter = t_enter, .t_exit = t_exit };
    }

    /// Distance where the ray crosses `p`, or null when the ray runs parallel
    /// to the plane or the crossing is behind the origin.
    pub fn intersectPlane(r: Ray, p: Plane) ?f32 {
        const denom = Vec3.dot(p.normal, r.dir);
        if (@abs(denom) < parallel_epsilon) return null;
        const t = -p.distanceTo(r.origin) / denom;
        if (t < 0) return null;
        return t;
    }
};

const unit_box = Aabb.fromCenterHalf(Vec3.zero, .{ .x = 1, .y = 1, .z = 1 });
const diag = 1.0 / @sqrt(2.0);

test "Ray intersectAabb enters and exits the unit box" {
    const r = Ray{ .origin = .{ .x = -5, .y = 0, .z = 0 }, .dir = .{ .x = 1, .y = 0, .z = 0 } };
    const hit = r.intersectAabb(unit_box).?;
    try std.testing.expectApproxEqAbs(@as(f32, 4), hit.t_enter, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 6), hit.t_exit, 1e-6);
    const entry = r.at(hit.t_enter);
    try std.testing.expectApproxEqAbs(@as(f32, -1), entry.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), entry.y, 1e-6);
}

test "Ray intersectAabb swaps slabs for negative directions" {
    const neg_x = Ray{ .origin = .{ .x = 5, .y = 0, .z = 0 }, .dir = .{ .x = -1, .y = 0, .z = 0 } };
    const hx = neg_x.intersectAabb(unit_box).?;
    try std.testing.expectApproxEqAbs(@as(f32, 4), hx.t_enter, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 6), hx.t_exit, 1e-6);

    const neg_y = Ray{ .origin = .{ .x = 0, .y = 5, .z = 0 }, .dir = .{ .x = 0, .y = -1, .z = 0 } };
    const hy = neg_y.intersectAabb(unit_box).?;
    try std.testing.expectApproxEqAbs(@as(f32, 4), hy.t_enter, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 6), hy.t_exit, 1e-6);
}

test "Ray intersectAabb diagonal ray hits the corner region" {
    const r = Ray{ .origin = .{ .x = -5, .y = -5, .z = 0 }, .dir = .{ .x = diag, .y = diag, .z = 0 } };
    const hit = r.intersectAabb(unit_box).?;
    try std.testing.expectApproxEqAbs(4.0 / diag, hit.t_enter, 1e-5);
    try std.testing.expectApproxEqAbs(6.0 / diag, hit.t_exit, 1e-5);
    const entry = r.at(hit.t_enter);
    try std.testing.expectApproxEqAbs(@as(f32, -1), entry.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1), entry.y, 1e-5);
}

test "Ray intersectAabb diagonal ray misses when slabs do not overlap" {
    const r = Ray{ .origin = .{ .x = -5, .y = -8, .z = 0 }, .dir = .{ .x = diag, .y = diag, .z = 0 } };
    try std.testing.expect(r.intersectAabb(unit_box) == null);
}

test "Ray intersectAabb grazes a corner as a single point" {
    const r = Ray{ .origin = .{ .x = -5, .y = -7, .z = 0 }, .dir = .{ .x = diag, .y = diag, .z = 0 } };
    const hit = r.intersectAabb(unit_box).?;
    try std.testing.expectApproxEqAbs(6.0 / diag, hit.t_enter, 1e-5);
    try std.testing.expectApproxEqAbs(6.0 / diag, hit.t_exit, 1e-5);
    const corner = r.at(hit.t_enter);
    try std.testing.expectApproxEqAbs(@as(f32, 1), corner.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1), corner.y, 1e-5);
}

test "Ray intersectAabb ray starting on the surface enters at t 0" {
    const r = Ray{ .origin = .{ .x = -1, .y = 0, .z = 0 }, .dir = .{ .x = 1, .y = 0, .z = 0 } };
    const hit = r.intersectAabb(unit_box).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0), hit.t_enter, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), hit.t_exit, 1e-6);
}

test "Ray intersectAabb parallel outside the slabs misses" {
    const r = Ray{ .origin = .{ .x = -5, .y = 2, .z = 0 }, .dir = .{ .x = 1, .y = 0, .z = 0 } };
    try std.testing.expect(r.intersectAabb(unit_box) == null);
}

test "Ray intersectAabb parallel inside the slabs passes through" {
    const r = Ray{ .origin = .{ .x = -5, .y = 0.5, .z = 0 }, .dir = .{ .x = 1, .y = 0, .z = 0 } };
    const hit = r.intersectAabb(unit_box).?;
    try std.testing.expectApproxEqAbs(@as(f32, 4), hit.t_enter, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 6), hit.t_exit, 1e-6);
}

test "Ray intersectAabb reports start-inside via negative t_enter" {
    const r = Ray{ .origin = Vec3.zero, .dir = .{ .x = 1, .y = 0, .z = 0 } };
    const hit = r.intersectAabb(unit_box).?;
    try std.testing.expectApproxEqAbs(@as(f32, -1), hit.t_enter, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), hit.t_exit, 1e-6);
}

test "Ray intersectAabb box behind the origin misses" {
    const r = Ray{ .origin = .{ .x = 5, .y = 0, .z = 0 }, .dir = .{ .x = 1, .y = 0, .z = 0 } };
    try std.testing.expect(r.intersectAabb(unit_box) == null);
}

test "Ray intersectAabb zero-size box is a point" {
    const point = Aabb.fromCenterHalf(Vec3.zero, Vec3.zero);
    const through = Ray{ .origin = .{ .x = -5, .y = 0, .z = 0 }, .dir = .{ .x = 1, .y = 0, .z = 0 } };
    const hit = through.intersectAabb(point).?;
    try std.testing.expectApproxEqAbs(@as(f32, 5), hit.t_enter, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 5), hit.t_exit, 1e-6);

    const offset = Ray{ .origin = .{ .x = -5, .y = 0.1, .z = 0 }, .dir = .{ .x = 1, .y = 0, .z = 0 } };
    try std.testing.expect(offset.intersectAabb(point) == null);
}

test "Ray intersectPlane crossing distance" {
    const ground = Plane.fromNormalPoint(.{ .x = 0, .y = 1, .z = 0 }, Vec3.zero);
    const r = Ray{ .origin = .{ .x = 0, .y = -2, .z = 0 }, .dir = .{ .x = 0, .y = 1, .z = 0 } };
    const t = r.intersectPlane(ground).?;
    try std.testing.expectApproxEqAbs(@as(f32, 2), t, 1e-6);
}

test "Ray intersectPlane parallel and behind misses" {
    const ground = Plane.fromNormalPoint(.{ .x = 0, .y = 1, .z = 0 }, Vec3.zero);
    const parallel = Ray{ .origin = .{ .x = 0, .y = -2, .z = 0 }, .dir = .{ .x = 1, .y = 0, .z = 0 } };
    try std.testing.expect(parallel.intersectPlane(ground) == null);
    const away = Ray{ .origin = .{ .x = 0, .y = 1, .z = 0 }, .dir = .{ .x = 0, .y = 1, .z = 0 } };
    try std.testing.expect(away.intersectPlane(ground) == null);
    const on_plane = Ray{ .origin = Vec3.zero, .dir = .{ .x = 0, .y = -1, .z = 0 } };
    try std.testing.expectApproxEqAbs(@as(f32, 0), on_plane.intersectPlane(ground).?, 1e-6);
}
