//! The meshes particles collide with, sorted for the GPU to search. Made
//! from the collision triangles a map has anyway, on any thread, and handed
//! over with `Renderer.setParticleWorld`.

const std = @import("std");
const CollisionGrid = @import("CollisionGrid.zig");

/// Owns its grids; free with `deinit`, also right after handing it over.
pub const ParticleWorld = @This();

pub const Mesh = CollisionGrid.Mesh;

/// The map's, then the moving meshes'.
grids: []CollisionGrid,

/// `map` stays where it is, in world space, and each of `moving` is in its
/// own space, placed by a `ParticleShape`. Both are only read during the call.
pub fn init(gpa: std.mem.Allocator, map: Mesh, moving: []const Mesh) std.mem.Allocator.Error!ParticleWorld {
    const grids = try gpa.alloc(CollisionGrid, 1 + moving.len);
    @memset(grids, .{});
    var world: ParticleWorld = .{ .grids = grids };
    errdefer world.deinit(gpa);
    grids[0] = try .init(gpa, map);
    for (grids[1..], moving) |*grid, mesh| grid.* = try .init(gpa, mesh);
    return world;
}

pub fn deinit(world: *ParticleWorld, gpa: std.mem.Allocator) void {
    for (world.grids) |*grid| grid.deinit(gpa);
    gpa.free(world.grids);
}

/// What it takes on the GPU, bytes.
pub fn byteSize(world: *const ParticleWorld) usize {
    var size: usize = 0;
    for (world.grids) |*grid| {
        for (grid.parts()) |part| size += part.len;
    }
    return size;
}

/// The most triangles a particle may be tested against in one cell of any
/// mesh. Hundreds, as a very detailed prop has, make particles there slow.
pub fn fullestCell(world: *const ParticleWorld) u32 {
    var fullest: u32 = 0;
    for (world.grids) |*grid| fullest = @max(fullest, grid.fullestCell());
    return fullest;
}
