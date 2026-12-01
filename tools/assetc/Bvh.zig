//! A bounding volume tree over triangles for tracing rays, built by tinybvh
//! behind `bvh_shim.cpp`. Replacing the tracer means replacing the shim.

const std = @import("std");
const core = @import("core");
const Vec3 = core.math.Vec3;

/// Owns the tree and its vertex copy; free with `deinit`. Once built it is
/// read-only, so any number of threads may trace it at once.
const Bvh = @This();

handle: *anyopaque,
/// Three vertices per triangle, four floats each, as tinybvh reads them.
vertices: [][4]f32,

/// A ray's nearest hit.
pub const Hit = extern struct {
    /// Distance along the ray, in units of its direction's length.
    t: f32,
    /// Index of the triangle, in the order given to `init`.
    triangle: u32,
};

extern fn ousia_bvh_create(vertices: [*]const [4]f32, triangle_count: u32) *anyopaque;
extern fn ousia_bvh_destroy(handle: *anyopaque) void;
extern fn ousia_bvh_intersect(handle: *const anyopaque, origin: *const [3]f32, direction: *const [3]f32, t_max: f32, hit: *Hit) bool;
extern fn ousia_bvh_occluded(handle: *const anyopaque, origin: *const [3]f32, direction: *const [3]f32, t_max: f32) bool;

/// Builds a tree over `triangles`, each three indices into `positions`.
pub fn init(allocator: std.mem.Allocator, positions: []const Vec3, triangles: []const [3]u32) error{ OutOfMemory, TooManyTriangles }!Bvh {
    const count = std.math.cast(u32, triangles.len) orelse return error.TooManyTriangles;
    const vertices = try allocator.alloc([4]f32, triangles.len * 3);
    errdefer allocator.free(vertices);
    for (triangles, 0..) |triangle, i| {
        for (triangle, 0..) |index, corner| {
            const p = positions[index];
            vertices[i * 3 + corner] = .{ p.x, p.y, p.z, 0 };
        }
    }
    return .{ .handle = ousia_bvh_create(vertices.ptr, count), .vertices = vertices };
}

pub fn deinit(bvh: *Bvh, allocator: std.mem.Allocator) void {
    ousia_bvh_destroy(bvh.handle);
    allocator.free(bvh.vertices);
    bvh.* = undefined;
}

/// The nearest triangle, front or back, that the ray from `origin` along
/// `direction` hits before `t_max`; null when there is none.
pub fn intersect(bvh: Bvh, origin: Vec3, direction: Vec3, t_max: f32) ?Hit {
    var hit: Hit = undefined;
    if (!ousia_bvh_intersect(bvh.handle, &array(origin), &array(direction), t_max, &hit)) return null;
    return hit;
}

/// Whether any triangle lies on the ray from `origin` along `direction` before `t_max`.
pub fn occluded(bvh: Bvh, origin: Vec3, direction: Vec3, t_max: f32) bool {
    return ousia_bvh_occluded(bvh.handle, &array(origin), &array(direction), t_max);
}

fn array(v: Vec3) [3]f32 {
    return .{ v.x, v.y, v.z };
}

const testing = std.testing;

// A random triangle soup and rays through it, checked against testing
// every triangle, so the tree's traversal agrees with plain geometry.
test "hits match a brute-force search" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var positions: [300]Vec3 = undefined;
    for (&positions) |*p| p.* = .{ .x = random.float(f32) * 10 - 5, .y = random.float(f32) * 10 - 5, .z = random.float(f32) * 10 - 5 };
    var triangles: [100][3]u32 = undefined;
    for (&triangles, 0..) |*t, i| t.* = .{ @intCast(i * 3), @intCast(i * 3 + 1), @intCast(i * 3 + 2) };
    var bvh: Bvh = try .init(testing.allocator, &positions, &triangles);
    defer bvh.deinit(testing.allocator);

    var hits: usize = 0;
    for (0..500) |_| {
        const origin: Vec3 = .{ .x = random.float(f32) * 12 - 6, .y = random.float(f32) * 12 - 6, .z = -8 };
        const direction = (Vec3{ .x = random.float(f32) - 0.5, .y = random.float(f32) - 0.5, .z = 1 }).normalized();
        const expected = bruteForce(&positions, &triangles, origin, direction);
        const got = bvh.intersect(origin, direction, 100);
        try testing.expectEqual(expected != null, got != null);
        try testing.expectEqual(expected != null, bvh.occluded(origin, direction, 100));
        if (expected) |e| {
            hits += 1;
            try testing.expectApproxEqAbs(e.t, got.?.t, 1e-3);
            try testing.expectEqual(e.triangle, got.?.triangle);
        }
    }
    try testing.expect(hits > 20);
}

test "a ray stops at t_max" {
    const positions = [_]Vec3{ .{ .x = -1, .y = -1, .z = 5 }, .{ .x = 1, .y = -1, .z = 5 }, .{ .x = 0, .y = 1, .z = 5 } };
    var bvh: Bvh = try .init(testing.allocator, &positions, &.{.{ 0, 1, 2 }});
    defer bvh.deinit(testing.allocator);
    const forward: Vec3 = .{ .x = 0, .y = 0, .z = 1 };
    try testing.expect(bvh.intersect(.{ .x = 0, .y = 0, .z = 0 }, forward, 4.9) == null);
    try testing.expect(!bvh.occluded(.{ .x = 0, .y = 0, .z = 0 }, forward, 4.9));
    try testing.expectApproxEqAbs(@as(f32, 5), bvh.intersect(.{ .x = 0, .y = 0, .z = 0 }, forward, 5.1).?.t, 1e-5);
    try testing.expect(bvh.intersect(.{ .x = 0, .y = 0, .z = 0 }, forward.scale(-1), 100) == null);
}

fn bruteForce(positions: []const Vec3, triangles: []const [3]u32, origin: Vec3, direction: Vec3) ?Hit {
    var best: ?Hit = null;
    for (triangles, 0..) |t, i| {
        const a = positions[t[0]];
        const e1 = positions[t[1]].sub(a);
        const e2 = positions[t[2]].sub(a);
        const p = direction.cross(e2);
        const det = e1.dot(p);
        if (@abs(det) < 1e-9) continue;
        const s = origin.sub(a);
        const u = s.dot(p) / det;
        const q = s.cross(e1);
        const v = direction.dot(q) / det;
        const distance = e2.dot(q) / det;
        if (u < 0 or v < 0 or u + v > 1 or distance < 0) continue;
        if (best == null or distance < best.?.t) best = .{ .t = distance, .triangle = @intCast(i) };
    }
    return best;
}
