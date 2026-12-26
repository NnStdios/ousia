//! For tests: the corner of `sim.TestLevel` with the acoustic wall, as boxes,
//! as `audio` cannot see `sim`. Everything is closed concrete.

const std = @import("std");
const core = @import("core");

const Vec3 = core.math.Vec3;
const Map = core.map_format.Map;

const Box = struct { min: Vec3, max: Vec3 };

fn box(min_x: f32, min_y: f32, min_z: f32, max_x: f32, max_y: f32, max_z: f32) Box {
    return .{ .min = .{ .x = min_x, .y = min_y, .z = min_z }, .max = .{ .x = max_x, .y = max_y, .z = max_z } };
}

const boxes = [_]Box{
    box(-16, -1, -16, 16, 0, 16),
    box(-17, 0, -17, -16, 5, 17),
    box(16, 0, -17, 17, 5, 17),
    box(-16, 0, -17, 16, 5, -16),
    box(-16, 0, 16, 16, 5, 17),
    box(-4, 0, -9.1, 0, 4, -8.9),
    box(-6, 0, -9.015, -4, 4, -8.985),
    box(-8, 0, -9.15, -6, 4, -8.85),
    box(-9.5, 0, -9.1, -8, 4, -8.9),
    box(-12, 0, -9.1, -10.5, 4, -8.9),
    box(-13, 0, -9.1, -12, 4, -8.9),
    box(-16, 0, -9.1, -15, 4, -8.9),
    box(-15, 2.5, -9.1, -13, 4, -8.9),
};

const faces_per_box = 12;
const box_triangles = [faces_per_box][3]u32{
    .{ 0, 1, 2 }, .{ 0, 2, 3 }, .{ 4, 6, 5 }, .{ 4, 7, 6 },
    .{ 0, 4, 5 }, .{ 0, 5, 1 }, .{ 1, 5, 6 }, .{ 1, 6, 2 },
    .{ 2, 6, 7 }, .{ 2, 7, 3 }, .{ 3, 7, 4 }, .{ 3, 4, 0 },
};

/// Everything in it is allocated from `arena`.
pub fn create(arena: std.mem.Allocator) std.mem.Allocator.Error!Map {
    const vertices = try arena.alloc(Vec3, boxes.len * 8);
    const triangles = try arena.alloc([3]u32, boxes.len * faces_per_box);
    const materials = try arena.alloc(u32, triangles.len);
    const thicknesses = try arena.alloc(f32, triangles.len);
    @memset(materials, 0);
    @memset(thicknesses, 0.2);
    for (boxes, 0..) |item, index| {
        const first: u32 = @intCast(index * 8);
        const low = item.min;
        const high = item.max;
        vertices[first..][0..8].* = .{
            .{ .x = low.x, .y = low.y, .z = low.z },    .{ .x = high.x, .y = low.y, .z = low.z },
            .{ .x = high.x, .y = low.y, .z = high.z },  .{ .x = low.x, .y = low.y, .z = high.z },
            .{ .x = low.x, .y = high.y, .z = low.z },   .{ .x = high.x, .y = high.y, .z = low.z },
            .{ .x = high.x, .y = high.y, .z = high.z }, .{ .x = low.x, .y = high.y, .z = high.z },
        };
        for (triangles[index * faces_per_box ..][0..faces_per_box], box_triangles) |*triangle, corners| {
            triangle.* = .{ corners[0] + first, corners[1] + first, corners[2] + first };
        }
    }
    const list = try arena.alloc(core.map_format.Material, 1);
    list[0] = .{ .substance = .{ .sound = .{ .transmission = .{ 0.015, 0.002, 0.001 }, .reference_thickness = 0.2 } } };
    return .{ .materials = list, .collision_vertices = vertices, .collision_triangles = triangles, .collision_materials = materials, .collision_thickness = thicknesses };
}
