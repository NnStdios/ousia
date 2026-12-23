//! The triangles of meshes that do not deform, as rays meet them: a
//! structure for each mesh and choice of its parts, built the first time it
//! is wanted and kept until the mesh is destroyed.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const AccelerationStructure = @import("AccelerationStructure.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Meshes = @import("Meshes.zig");
const Retired = @import("Retired.zig").Retired;
const Mesh = @import("../Mesh.zig");

const log = core.log;

/// Owns the structures; free with `deinit` once the GPU is done with them.
/// Main thread only.
pub const BottomLevels = @This();

pub const Error = AccelerationStructure.Error;

/// Indices of a mesh, which become a geometry of their own, so that a hit
/// says which it met.
pub const Range = struct {
    first_index: u32,
    index_count: u32,
};

const Level = struct {
    mesh: Mesh,
    /// Owned.
    ranges: []const Range,
    vertices: vk.DeviceAddress,
    indices: vk.DeviceAddress,
    vertex_count: u32,
    structure: AccelerationStructure,
    scratch_size: u64,
    is_built: bool = false,

    fn holds(level: *const Level, mesh: Mesh, ranges: []const Range) bool {
        if (level.mesh.handle.id != mesh.handle.id or level.ranges.len != ranges.len) return false;
        for (level.ranges, ranges) |a, b| if (!std.meta.eql(a, b)) return false;
        return true;
    }
};

gpa: std.mem.Allocator,
levels: std.ArrayList(Level) = .empty,
retired: Retired(AccelerationStructure) = .{},
geometries: std.ArrayList(vk.AccelerationStructureGeometryKHR) = .empty,
spans: std.ArrayList(vk.AccelerationStructureBuildRangeInfoKHR) = .empty,

pub fn init(gpa: std.mem.Allocator) BottomLevels {
    return .{ .gpa = gpa };
}

pub fn deinit(bottoms: *BottomLevels, context: *const Context, allocator: *GpuAllocator) void {
    for (bottoms.levels.items) |*level| {
        level.structure.deinit(context, allocator);
        bottoms.gpa.free(level.ranges);
    }
    bottoms.levels.deinit(bottoms.gpa);
    bottoms.retired.deinit(bottoms.gpa, context, allocator);
    bottoms.geometries.deinit(bottoms.gpa);
    bottoms.spans.deinit(bottoms.gpa);
}

/// Gives up the structures of meshes destroyed since, and frees those no
/// frame in flight uses any more, `submitted` frames in.
pub fn collect(bottoms: *BottomLevels, context: *const Context, allocator: *GpuAllocator, meshes: *const Meshes, submitted: u64) std.mem.Allocator.Error!void {
    bottoms.retired.collect(context, allocator, submitted);
    var i: usize = 0;
    while (i < bottoms.levels.items.len) {
        if (meshes.get(bottoms.levels.items[i].mesh) != null) {
            i += 1;
        } else try bottoms.retire(i, submitted);
    }
}

/// Gives up every structure, wanted until `submitted` frames in.
pub fn clear(bottoms: *BottomLevels, submitted: u64) std.mem.Allocator.Error!void {
    while (bottoms.levels.items.len > 0) try bottoms.retire(bottoms.levels.items.len - 1, submitted);
}

fn retire(bottoms: *BottomLevels, index: usize, submitted: u64) std.mem.Allocator.Error!void {
    try bottoms.retired.reserve(bottoms.gpa, 1);
    const level = bottoms.levels.swapRemove(index);
    bottoms.retired.add(level.structure, submitted);
    bottoms.gpa.free(level.ranges);
}

/// The address of the structure holding `ranges` of `mesh`, whole triangles
/// inside it, whose data is `drawable`. A new one is built by the next `recordBuilds`.
pub fn get(bottoms: *BottomLevels, context: *const Context, allocator: *GpuAllocator, mesh: Mesh, drawable: Meshes.Drawable, ranges: []const Range) Error!vk.DeviceAddress {
    for (bottoms.levels.items) |*level| if (level.holds(mesh, ranges)) return level.structure.address;
    try bottoms.levels.ensureUnusedCapacity(bottoms.gpa, 1);
    const own_ranges = try bottoms.gpa.dupe(Range, ranges);
    errdefer bottoms.gpa.free(own_ranges);
    var level: Level = .{
        .mesh = mesh,
        .ranges = own_ranges,
        .vertices = drawable.vertices,
        .indices = drawable.vertices + drawable.index_offset,
        .vertex_count = drawable.vertex_count,
        .structure = undefined,
        .scratch_size = undefined,
    };
    const sizes = try bottoms.sizesOf(context, &level);
    level.structure = try .init(context, allocator, .bottom_level_khr, sizes.acceleration_structure_size);
    level.scratch_size = sizes.build_scratch_size;
    bottoms.levels.appendAssumeCapacity(level);
    log.debug(.render, "ray tracing structure of mesh slot {d}, {d} parts: {d} KiB, {d} KiB in all", .{ mesh.handle.index(), ranges.len, level.structure.size / 1024, bottoms.totalSize() / 1024 });
    return level.structure.address;
}

/// Bytes the structures take.
fn totalSize(bottoms: *const BottomLevels) u64 {
    var total: u64 = 0;
    for (bottoms.levels.items) |*level| total += level.structure.size;
    return total;
}

fn sizesOf(bottoms: *BottomLevels, context: *const Context, level: *const Level) std.mem.Allocator.Error!vk.AccelerationStructureBuildSizesInfoKHR {
    try bottoms.describe(level);
    const counts = try bottoms.gpa.alloc(u32, level.ranges.len);
    defer bottoms.gpa.free(counts);
    for (counts, level.ranges) |*count, range| count.* = range.index_count / 3;
    var sizes: vk.AccelerationStructureBuildSizesInfoKHR = .{ .acceleration_structure_size = 0, .update_scratch_size = 0, .build_scratch_size = 0 };
    context.device.api().getAccelerationStructureBuildSizesKHR(.device_khr, &bottoms.buildInfo(level, 0), counts.ptr, &sizes);
    return sizes;
}

/// Scratch memory `recordBuilds` wants, each build's starting at a multiple of `alignment`.
pub fn scratchSize(bottoms: *const BottomLevels, alignment: u64) u64 {
    var total: u64 = 0;
    for (bottoms.levels.items) |*level| {
        if (!level.is_built) total += std.mem.alignForward(u64, level.scratch_size, alignment);
    }
    return total;
}

/// Builds what is new, using the scratch memory at `scratch`. Whether anything was.
pub fn recordBuilds(bottoms: *BottomLevels, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, scratch: vk.DeviceAddress, alignment: u64) std.mem.Allocator.Error!bool {
    var at = scratch;
    for (bottoms.levels.items) |*level| {
        if (level.is_built) continue;
        try bottoms.describe(level);
        vkd.cmdBuildAccelerationStructuresKHR(command_buffer, &.{bottoms.buildInfo(level, at)}, &.{bottoms.spans.items.ptr});
        at += std.mem.alignForward(u64, level.scratch_size, alignment);
        level.is_built = true;
    }
    return at != scratch;
}

/// Fills `geometries` and `spans` with the ranges of `level`.
fn describe(bottoms: *BottomLevels, level: *const Level) std.mem.Allocator.Error!void {
    bottoms.geometries.clearRetainingCapacity();
    bottoms.spans.clearRetainingCapacity();
    for (level.ranges) |range| {
        try bottoms.geometries.append(bottoms.gpa, .{
            .geometry_type = .triangles_khr,
            .geometry = .{ .triangles = .{
                .vertex_format = .r32g32b32_sfloat,
                .vertex_data = .{ .device_address = level.vertices },
                .vertex_stride = @sizeOf(Mesh.Vertex),
                .max_vertex = level.vertex_count - 1,
                .index_type = .uint32,
                .index_data = .{ .device_address = level.indices },
                .transform_data = .{ .device_address = 0 },
            } },
            .flags = .{ .opaque_khr = true },
        });
        try bottoms.spans.append(bottoms.gpa, .{
            .primitive_count = range.index_count / 3,
            .primitive_offset = range.first_index * @sizeOf(u32),
            .first_vertex = 0,
            .transform_offset = 0,
        });
    }
}

/// How `level` is built from what `describe` filled last.
fn buildInfo(bottoms: *const BottomLevels, level: *const Level, scratch: vk.DeviceAddress) vk.AccelerationStructureBuildGeometryInfoKHR {
    return .{
        .type = .bottom_level_khr,
        .flags = .{ .prefer_fast_trace_khr = true },
        .mode = .build_khr,
        // Not made yet when only its size is asked for.
        .dst_acceleration_structure = if (scratch == 0) .null else level.structure.handle,
        .geometry_count = @intCast(bottoms.geometries.items.len),
        .p_geometries = bottoms.geometries.items.ptr,
        .scratch_data = .{ .device_address = scratch },
    };
}

comptime {
    std.debug.assert(@offsetOf(Mesh.Vertex, "position") == 0);
}

test "a structure is found again only for the same mesh and parts" {
    const a: Mesh = .{ .handle = .{ .id = 1 } };
    const b: Mesh = .{ .handle = .{ .id = 2 } };
    const ranges = [_]Range{ .{ .first_index = 0, .index_count = 6 }, .{ .first_index = 6, .index_count = 3 } };
    const level: Level = .{ .mesh = a, .ranges = &ranges, .vertices = 0, .indices = 0, .vertex_count = 3, .structure = undefined, .scratch_size = 0 };
    try std.testing.expect(level.holds(a, &ranges));
    try std.testing.expect(!level.holds(b, &ranges));
    try std.testing.expect(!level.holds(a, ranges[0..1]));
    try std.testing.expect(!level.holds(a, &.{ ranges[1], ranges[0] }));
}

test "scratch memory is set aside only for what is not built, aligned" {
    var levels = [_]Level{
        .{ .mesh = undefined, .ranges = &.{}, .vertices = 0, .indices = 0, .vertex_count = 3, .structure = undefined, .scratch_size = 100 },
        .{ .mesh = undefined, .ranges = &.{}, .vertices = 0, .indices = 0, .vertex_count = 3, .structure = undefined, .scratch_size = 129, .is_built = true },
        .{ .mesh = undefined, .ranges = &.{}, .vertices = 0, .indices = 0, .vertex_count = 3, .structure = undefined, .scratch_size = 129 },
    };
    const bottoms: BottomLevels = .{ .gpa = std.testing.allocator, .levels = .initBuffer(&levels) };
    var all = bottoms;
    all.levels.items.len = levels.len;
    try std.testing.expectEqual(128 + 256, all.scratchSize(128));
}
