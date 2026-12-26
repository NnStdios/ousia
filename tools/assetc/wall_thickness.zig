//! Measures how thick every wall of a map is, for what passes through them,
//! such as sound. See `doc/MAPS.md`.

const std = @import("std");
const core = @import("core");
const Bvh = @import("Bvh.zig");
const format = core.map_format;
const Vec3 = core.math.Vec3;

pub const Error = std.mem.Allocator.Error || error{TooManyTriangles};

/// Back from a triangle before tracing into its solid, so a ray cannot miss
/// the far side of a thin wall, or hit the triangle it started on, m.
const ray_offset = 1e-3;
/// Farther than this is no wall, m.
const thickness_max = 64;

/// Fills in `map`'s wall thicknesses, allocated in `allocator`, an arena.
pub fn apply(allocator: std.mem.Allocator, map: *format.Map) Error!void {
    map.collision_thickness = try thicknesses(allocator, map.collision_vertices, map.collision_triangles);
    const mover_thickness = try allocator.alloc(f32, map.mover_collision_triangles.len);
    for (map.movers) |mover| {
        const vertices = map.mover_collision_vertices[mover.first_collision_vertex..][0..mover.collision_vertex_count];
        const triangles = map.mover_collision_triangles[mover.first_collision_triangle..][0..mover.collision_triangle_count];
        @memcpy(mover_thickness[mover.first_collision_triangle..][0..triangles.len], try thicknesses(allocator, vertices, triangles));
    }
    map.mover_collision_thickness = mover_thickness;
}

/// Per triangle, how far it is through the solid behind it, m, or 0 when
/// nothing lies behind it: an open mesh. Measured from each triangle's centre.
fn thicknesses(allocator: std.mem.Allocator, vertices: []const Vec3, triangles: []const [3]u32) Error![]f32 {
    const result = try allocator.alloc(f32, triangles.len);
    if (triangles.len == 0) return result;
    var bvh: Bvh = try .init(allocator, vertices, triangles);
    defer bvh.deinit(allocator);
    for (result, triangles) |*thickness, triangle| {
        const a = vertices[triangle[0]];
        const b = vertices[triangle[1]];
        const c = vertices[triangle[2]];
        const inwards = c.sub(a).cross(b.sub(a)).normalized();
        thickness.* = 0;
        if (inwards.lengthSq() == 0) continue;
        const centre = a.add(b).add(c).scale(1.0 / 3.0);
        const hit = bvh.intersect(centre.add(inwards.scale(ray_offset)), inwards, thickness_max) orelse continue;
        thickness.* = hit.t + ray_offset;
    }
    return result;
}

const testing = std.testing;

/// A box of `depth` along X, wound to face out in our left-handed world.
const box_vertices = [_]Vec3{
    .{ .x = 0, .y = 0, .z = 0 }, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 1, .y = 1, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 },
    .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 1 }, .{ .x = 1, .y = 1, .z = 1 }, .{ .x = 0, .y = 1, .z = 1 },
};

test "a triangle's thickness is the distance to the far side of its solid" {
    const depth = 0.25;
    var vertices = box_vertices;
    for (vertices[4..]) |*vertex| vertex.z = depth;
    const triangles = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 3, 2 }, .{ 4, 5, 6 }, .{ 4, 6, 7 } };
    const thickness = try thicknesses(testing.allocator, &vertices, &triangles);
    defer testing.allocator.free(thickness);
    for (thickness) |value| try testing.expectApproxEqAbs(depth, value, 1e-4);
}

test "an open mesh has no thickness" {
    const triangles = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 3, 2 } };
    const thickness = try thicknesses(testing.allocator, &box_vertices, &triangles);
    defer testing.allocator.free(thickness);
    for (thickness) |value| try testing.expectEqual(0, value);
}
