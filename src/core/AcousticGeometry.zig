//! What sound can hit, as plain data: all a spatializer or a sound bake gets
//! to know of a map. Solid triangles only, in world metres, with each wall's thickness
//! already worked into what it lets through.

const std = @import("std");
const format = @import("map_format.zig");
const math = @import("math.zig");

const Acoustic = @import("material_format.zig").Acoustic;
const Vec3 = math.Vec3;
const Pose = math.Pose;

/// Owns everything in it and depends on nothing else. Free with `destroy`.
const AcousticGeometry = @This();

/// A material at one thickness.
pub const Surface = struct {
    acoustic: Acoustic,
    /// Part of a closed solid, so a ray through it meets two sides. Its
    /// `transmission` is for the whole wall.
    closed: bool,
};

pub const Mesh = struct {
    vertices: []const Vec3 = &.{},
    triangles: []const [3]u32 = &.{},
    /// One per triangle, an index into `AcousticGeometry.surfaces`.
    surfaces: []const u32 = &.{},

    /// The smallest box round the mesh, or null if it has no triangles.
    pub fn bounds(mesh: Mesh) ?Box {
        if (mesh.triangles.len == 0) return null;
        var box: Box = .{ .min = mesh.vertices[0], .max = mesh.vertices[0] };
        for (mesh.vertices[1..]) |vertex| {
            box.min = .{ .x = @min(box.min.x, vertex.x), .y = @min(box.min.y, vertex.y), .z = @min(box.min.z, vertex.z) };
            box.max = .{ .x = @max(box.max.x, vertex.x), .y = @max(box.max.y, vertex.y), .z = @max(box.max.z, vertex.z) };
        }
        return box;
    }
};

/// An axis-aligned box.
pub const Box = struct { min: Vec3, max: Vec3 };

/// Thicknesses this many steps per doubling count as one, so a map stays at a
/// few surfaces: a step is 1.5 dB.
const thickness_steps_per_doubling = 4;

const SurfaceKey = struct {
    /// Index in the map's materials, or `format.none`.
    material: u32,
    /// Steps away from the material's reference thickness; null with none measured.
    step: ?i16,
};

/// Finds or adds surfaces while a `AcousticGeometry` is built.
const SurfaceTable = struct {
    allocator: std.mem.Allocator,
    materials: []const format.Material,
    surfaces: std.ArrayList(Surface) = .empty,
    indices: std.AutoHashMapUnmanaged(SurfaceKey, u32) = .empty,

    fn index(table: *SurfaceTable, material: u32, thickness: f32) std.mem.Allocator.Error!?u32 {
        const acoustic: Acoustic = if (material == format.none) .{} else table.materials[material].substance.sound;
        if (acoustic.blocks_sound == 0) return null;
        const step: ?i16 = if (thickness > 0) @intFromFloat(@round(@log2(thickness / acoustic.reference_thickness) * thickness_steps_per_doubling)) else null;
        const key: SurfaceKey = .{ .material = material, .step = step };
        const entry = try table.indices.getOrPut(table.allocator, key);
        if (entry.found_existing) return entry.value_ptr.*;
        entry.value_ptr.* = @intCast(table.surfaces.items.len);
        try table.surfaces.append(table.allocator, surfaceAt(acoustic, step));
        return entry.value_ptr.*;
    }
};

fn surfaceAt(acoustic: Acoustic, step: ?i16) Surface {
    var surface: Surface = .{ .acoustic = acoustic, .closed = step != null };
    const doublings = @as(f32, @floatFromInt(step orelse return surface)) / thickness_steps_per_doubling;
    const scale = std.math.pow(f32, 2, -doublings);
    for (&surface.acoustic.transmission) |*band| band.* = @min(band.* * scale, 1);
    return surface;
}

arena: std.heap.ArenaAllocator,
surfaces: []const Surface,
/// What never moves.
world: Mesh,
/// One per map mover, in the mover's own space.
bodies: []const Mesh,
/// Where each of `bodies` starts.
body_poses: []const Pose,

/// Copies what sound needs from `map`, which is only read during the call.
pub fn create(gpa: std.mem.Allocator, map: format.Map) std.mem.Allocator.Error!*AcousticGeometry {
    const geometry = try gpa.create(AcousticGeometry);
    errdefer gpa.destroy(geometry);
    geometry.arena = .init(gpa);
    errdefer geometry.arena.deinit();
    const allocator = geometry.arena.allocator();

    var table: SurfaceTable = .{ .allocator = allocator, .materials = map.materials };
    geometry.world = try solidMesh(&table, map.collision_vertices, map.collision_triangles, map.collision_materials, map.collision_thickness);
    const bodies = try allocator.alloc(Mesh, map.movers.len);
    const poses = try allocator.alloc(Pose, map.movers.len);
    for (map.movers, bodies, poses) |mover, *body, *pose| {
        body.* = try bodyMesh(&table, map, mover);
        pose.* = mover.start;
    }
    geometry.bodies = bodies;
    geometry.body_poses = poses;
    geometry.surfaces = table.surfaces.items;
    return geometry;
}

pub fn destroy(geometry: *AcousticGeometry) void {
    const gpa = geometry.arena.child_allocator;
    geometry.arena.deinit();
    gpa.destroy(geometry);
}

/// `triangles` less those whose material lets sound through. `materials` and
/// `thicknesses` may be empty, when none of the triangles say.
fn solidMesh(table: *SurfaceTable, vertices: []const Vec3, triangles: []const [3]u32, materials: []const u32, thicknesses: []const f32) std.mem.Allocator.Error!Mesh {
    const allocator = table.allocator;
    var solid: std.ArrayList([3]u32) = try .initCapacity(allocator, triangles.len);
    var surfaces: std.ArrayList(u32) = try .initCapacity(allocator, triangles.len);
    for (triangles, 0..) |triangle, i| {
        const material = if (i < materials.len) materials[i] else format.none;
        const thickness = if (i < thicknesses.len) thicknesses[i] else 0;
        const surface = try table.index(material, thickness) orelse continue;
        solid.appendAssumeCapacity(triangle);
        surfaces.appendAssumeCapacity(surface);
    }
    return .{ .vertices = try allocator.dupe(Vec3, vertices), .triangles = solid.items, .surfaces = surfaces.items };
}

fn bodyMesh(table: *SurfaceTable, map: format.Map, mover: format.Mover) std.mem.Allocator.Error!Mesh {
    const triangle_materials = try table.allocator.alloc(u32, mover.collision_triangle_count);
    @memset(triangle_materials, format.none);
    for (map.mover_surfaces[mover.first_surface..][0..mover.surface_count]) |surface| {
        @memset(triangle_materials[surface.first_index / 3 ..][0 .. surface.index_count / 3], surface.material);
    }
    const vertices = map.mover_collision_vertices[mover.first_collision_vertex..][0..mover.collision_vertex_count];
    const triangles = map.mover_collision_triangles[mover.first_collision_triangle..][0..mover.collision_triangle_count];
    const thicknesses = if (map.mover_collision_thickness.len == 0) &.{} else map.mover_collision_thickness[mover.first_collision_triangle..][0..mover.collision_triangle_count];
    return solidMesh(table, vertices, triangles, triangle_materials, thicknesses);
}

/// Tells apart worlds that sound differently, so a bake of another one can be
/// refused. Changes with any triangle or surface, and not with movers.
pub fn worldHash(geometry: *const AcousticGeometry) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    hasher.update(std.mem.sliceAsBytes(geometry.world.vertices));
    hasher.update(std.mem.sliceAsBytes(geometry.world.triangles));
    hasher.update(std.mem.sliceAsBytes(geometry.world.surfaces));
    for (geometry.surfaces) |surface| {
        const acoustic = surface.acoustic;
        hasher.update(std.mem.sliceAsBytes(&acoustic.absorption));
        hasher.update(std.mem.asBytes(&acoustic.scattering));
        hasher.update(std.mem.sliceAsBytes(&acoustic.transmission));
    }
    return hasher.final();
}

/// What a sound keeps on passing through body `index`, or null if it has no
/// solid part. Its first triangle speaks for all of it.
pub fn bodyTransmission(geometry: *const AcousticGeometry, index: usize) ?[3]f32 {
    const surfaces = geometry.bodies[index].surfaces;
    if (surfaces.len == 0) return null;
    return geometry.surfaces[surfaces[0]].acoustic.transmission;
}

const testing = std.testing;

test "triangles keep their material, unnamed ones are generic, and sound-letting ones are gone" {
    const map: format.Map = .{
        .materials = &.{ .{ .substance = .{ .sound = .{ .scattering = 0.5 } } }, .{ .substance = .{ .sound = .{ .blocks_sound = 0 } } } },
        .collision_vertices = &.{ .zero, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
        .collision_triangles = &.{ .{ 0, 1, 2 }, .{ 2, 1, 0 }, .{ 1, 2, 0 } },
        .collision_materials = &.{ 0, format.none, 1 },
    };
    const geometry: *AcousticGeometry = try .create(testing.allocator, map);
    defer geometry.destroy();
    try testing.expectEqualSlices([3]u32, &.{ .{ 0, 1, 2 }, .{ 2, 1, 0 } }, geometry.world.triangles);
    try testing.expectEqual(0.5, geometry.surfaces[geometry.world.surfaces[0]].acoustic.scattering);
    try testing.expectEqual(Surface{ .acoustic = .{}, .closed = false }, geometry.surfaces[geometry.world.surfaces[1]]);
}

test "a map that names no materials is all generic" {
    const map: format.Map = .{
        .collision_vertices = &.{ .zero, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
        .collision_triangles = &.{.{ 0, 1, 2 }},
    };
    const geometry: *AcousticGeometry = try .create(testing.allocator, map);
    defer geometry.destroy();
    try testing.expectEqualSlices(u32, &.{0}, geometry.world.surfaces);
}

test "a wall twice as thick lets through half, a thin one more, never over all of it" {
    const map: format.Map = .{
        .materials = &.{.{ .substance = .{ .sound = .{ .transmission = .{ 0.4, 0.2, 0.1 }, .reference_thickness = 0.1 } } }},
        .collision_vertices = &.{ .zero, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
        .collision_triangles = &.{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 2, 0 }, .{ 2, 0, 1 } },
        .collision_materials = &.{ 0, 0, 0, 0 },
        .collision_thickness = &.{ 0.1, 0.2, 0.0125, 0 },
    };
    const geometry: *AcousticGeometry = try .create(testing.allocator, map);
    defer geometry.destroy();
    const surfaces = geometry.world.surfaces;
    try testing.expectEqualSlices(f32, &.{ 0.4, 0.2, 0.1 }, &geometry.surfaces[surfaces[0]].acoustic.transmission);
    try testing.expectEqualSlices(f32, &.{ 0.2, 0.1, 0.05 }, &geometry.surfaces[surfaces[1]].acoustic.transmission);
    try testing.expectEqualSlices(f32, &.{ 1, 1, 0.8 }, &geometry.surfaces[surfaces[2]].acoustic.transmission);
    try testing.expect(geometry.surfaces[surfaces[0]].closed);
    try testing.expect(!geometry.surfaces[surfaces[3]].closed);
    try testing.expectEqualSlices(f32, &.{ 0.4, 0.2, 0.1 }, &geometry.surfaces[surfaces[3]].acoustic.transmission);
}

test "walls of nearly the same thickness share a surface" {
    const map: format.Map = .{
        .materials = &.{.{}},
        .collision_vertices = &.{ .zero, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
        .collision_triangles = &.{ .{ 0, 1, 2 }, .{ 0, 2, 1 } },
        .collision_materials = &.{ 0, 0 },
        .collision_thickness = &.{ 0.2, 0.2001 },
    };
    const geometry: *AcousticGeometry = try .create(testing.allocator, map);
    defer geometry.destroy();
    try testing.expectEqual(1, geometry.surfaces.len);
}

test "a body's triangles take their surface's material and its pose starts at the mover's" {
    const start: Pose = .{ .position = .{ .x = 3, .y = 0, .z = 0 } };
    const map: format.Map = .{
        .materials = &.{ .{ .substance = .{ .sound = .{ .scattering = 0.5 } } }, .{ .substance = .{ .sound = .{ .scattering = 0.25 } } } },
        .movers = &.{.{
            .kind = .door,
            .start = start,
            .surface_count = 2,
            .collision_vertex_count = 3,
            .collision_triangle_count = 3,
        }},
        .mover_surfaces = &.{ .{ .first_index = 0, .index_count = 6, .material = 1 }, .{ .first_index = 6, .index_count = 3, .material = 0 } },
        .mover_collision_vertices = &.{ .zero, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
        .mover_collision_triangles = &.{ .{ 0, 1, 2 }, .{ 2, 1, 0 }, .{ 1, 2, 0 } },
    };
    const geometry: *AcousticGeometry = try .create(testing.allocator, map);
    defer geometry.destroy();
    const surfaces = geometry.bodies[0].surfaces;
    try testing.expectEqual(0.25, geometry.surfaces[surfaces[0]].acoustic.scattering);
    try testing.expectEqual(surfaces[0], surfaces[1]);
    try testing.expectEqual(0.5, geometry.surfaces[surfaces[2]].acoustic.scattering);
    try testing.expectEqual(start, geometry.body_poses[0]);
}

test "a world's hash follows its triangles and what they are made of, not its movers" {
    const map: format.Map = .{
        .materials = &.{.{ .substance = .{ .sound = .{ .scattering = 0.5 } } }},
        .collision_vertices = &.{ .zero, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
        .collision_triangles = &.{.{ 0, 1, 2 }},
        .collision_materials = &.{0},
    };
    const geometry: *AcousticGeometry = try .create(testing.allocator, map);
    defer geometry.destroy();

    var moved = map;
    moved.collision_vertices = &.{ .zero, .{ .x = 2, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } };
    const moved_geometry: *AcousticGeometry = try .create(testing.allocator, moved);
    defer moved_geometry.destroy();
    try testing.expect(geometry.worldHash() != moved_geometry.worldHash());

    var softer = map;
    softer.materials = &.{.{ .substance = .{ .sound = .{ .scattering = 0.25 } } }};
    const softer_geometry: *AcousticGeometry = try .create(testing.allocator, softer);
    defer softer_geometry.destroy();
    try testing.expect(geometry.worldHash() != softer_geometry.worldHash());

    var with_door = map;
    with_door.movers = &.{.{ .kind = .door }};
    const door_geometry: *AcousticGeometry = try .create(testing.allocator, with_door);
    defer door_geometry.destroy();
    try testing.expectEqual(geometry.worldHash(), door_geometry.worldHash());
}
