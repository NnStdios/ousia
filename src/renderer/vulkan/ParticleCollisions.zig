//! What particles collide with, on the GPU: the grids of the meshes, in one
//! buffer filled once, and the moving shapes, written anew each frame. What
//! is done with them is in `shaders/particle_collision.slang`.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const BufferUploads = @import("BufferUploads.zig");
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const RetiredBuffers = @import("Retired.zig").Retired(GpuBuffer);
const ParticleBursts = @import("../ParticleBursts.zig");
const ParticleShapes = @import("../ParticleShapes.zig");
const ParticleWorld = @import("../ParticleWorld.zig");

/// Owns its buffer; free with `deinit` once the GPU is done with it. Main thread only.
pub const ParticleCollisions = @This();

pub const Error = GpuBuffer.Error || std.mem.Allocator.Error;

/// Each part of a grid starts at a multiple of this.
const part_alignment = 16;

/// Must match `CollisionGrid` in `shaders/particle_collision.slang`.
const GpuGrid = extern struct {
    cells: vk.DeviceAddress = 0,
    references: vk.DeviceAddress = 0,
    triangles: vk.DeviceAddress = 0,
    cell_size: f32 = 1,
    padding: u32 = 0,
    low: core.math.Vec3 = .zero,
    padding_2: u32 = 0,
    counts: [3]u32 = @splat(0),
    padding_3: u32 = 0,
};

/// Must match `ParticleWorld` in `shaders/particle_collision.slang`.
const GpuWorld = extern struct {
    grids: vk.DeviceAddress,
    shapes: vk.DeviceAddress,
    shape_count: u32,
    seconds: f32,
};

gpa: std.mem.Allocator,
/// Null while there are no triangles.
buffer: ?GpuBuffer = null,
/// The map's, then those of the moving meshes; none before `setWorld`.
grids: []GpuGrid = &.{},
/// How far each moving mesh reaches from its origin, m.
reaches: []f32 = &.{},
shapes: ParticleShapes = .{},
retired: RetiredBuffers = .{},

pub fn init(gpa: std.mem.Allocator) ParticleCollisions {
    return .{ .gpa = gpa };
}

pub fn deinit(collisions: *ParticleCollisions, context: *const Context, allocator: *GpuAllocator) void {
    collisions.retired.deinit(collisions.gpa, context, allocator);
    if (collisions.buffer) |*buffer| buffer.deinit(context, allocator);
    collisions.gpa.free(collisions.grids);
    collisions.gpa.free(collisions.reaches);
}

/// Copies `world` to go with the next of `uploads`, in place of the one
/// before, which frames up to the `submitted`-th may still read.
pub fn setWorld(collisions: *ParticleCollisions, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads, world: *const ParticleWorld, submitted: u64) Error!void {
    const gpa = collisions.gpa;
    try collisions.retired.reserve(gpa, 1);
    const grids = try gpa.alloc(GpuGrid, world.grids.len);
    errdefer gpa.free(grids);
    const reaches = try gpa.alloc(f32, world.grids.len - 1);
    errdefer gpa.free(reaches);
    for (reaches, world.grids[1..]) |*reach, grid| reach.* = grid.reach;
    const buffer = try fill(context, allocator, uploads, world, grids);

    if (collisions.buffer) |old| {
        uploads.cancel(old.handle);
        collisions.retired.add(old, submitted);
    }
    gpa.free(collisions.grids);
    gpa.free(collisions.reaches);
    collisions.buffer = buffer;
    collisions.grids = grids;
    collisions.reaches = reaches;
}

/// Makes the buffer of `world` and writes where its grids are in it into `grids`.
fn fill(context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads, world: *const ParticleWorld, grids: []GpuGrid) Error!?GpuBuffer {
    var size: u64 = 0;
    for (world.grids) |*grid| {
        for (grid.parts()) |part| size += std.mem.alignForward(u64, part.len, part_alignment);
    }
    if (size == 0) {
        @memset(grids, .{});
        return null;
    }
    var buffer: GpuBuffer = try .init(context, allocator, size, .device_local, "particle world");
    errdefer {
        uploads.cancel(buffer.handle);
        buffer.deinit(context, allocator);
    }
    var offset: u64 = 0;
    for (world.grids, grids) |*grid, *gpu| {
        var addresses: [3]vk.DeviceAddress = undefined;
        for (grid.parts(), &addresses) |part, *address| {
            address.* = buffer.address + offset;
            if (part.len > 0) try uploads.write(buffer.handle, offset, part);
            offset += std.mem.alignForward(u64, part.len, part_alignment);
        }
        gpu.* = .{ .cells = addresses[0], .references = addresses[1], .triangles = addresses[2], .cell_size = grid.cell_size, .low = grid.low, .counts = grid.counts };
    }
    return buffer;
}

/// Writes what `bursts` may collide with in the next frame recorded into
/// `arena`; the address of a `GpuWorld`.
pub fn write(collisions: *const ParticleCollisions, arena: *FrameArena, bursts: *ParticleBursts) FrameArena.Error!vk.DeviceAddress {
    var near: [ParticleShapes.shapes_max]ParticleShapes.GpuShape = undefined;
    const shapes = collisions.shapes.gather(bursts, collisions.reaches, &near);
    const nothing = [_]GpuGrid{.{}};
    const grids = if (collisions.grids.len > 0) collisions.grids else &nothing;
    const world: GpuWorld = .{
        .grids = (try arena.write(std.mem.sliceAsBytes(grids))).address,
        .shapes = (try arena.write(std.mem.sliceAsBytes(shapes))).address,
        .shape_count = @intCast(shapes.len),
        .seconds = collisions.shapes.secondsSinceRecorded(bursts.clock),
    };
    return (try arena.write(std.mem.asBytes(&world))).address;
}

comptime {
    std.debug.assert(@sizeOf(GpuGrid) == 64 and @offsetOf(GpuGrid, "counts") == 48 and @sizeOf(GpuWorld) == 24);
}
