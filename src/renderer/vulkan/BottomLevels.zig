//! The triangles of meshes that do not deform, as rays meet them: a
//! structure for each mesh and choice of its parts, built the first time it
//! is wanted and kept until the mesh is destroyed, or until other choices
//! took its place.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const AccelerationStructure = @import("AccelerationStructure.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Meshes = @import("Meshes.zig");
const Retired = @import("Retired.zig").Retired;
const TriangleBuilds = @import("TriangleBuilds.zig");
const Mesh = @import("../Mesh.zig");

const log = core.log;

/// Owns the structures; free with `deinit` once the GPU is done with them.
/// Main thread only.
pub const BottomLevels = @This();

pub const Error = AccelerationStructure.Error;

pub const Range = TriangleBuilds.Range;

/// Frames a choice of parts no draw wants outlives a new one of its mesh.
const frames_kept = 120;

const Level = struct {
    mesh: Mesh,
    /// Its ranges are owned.
    triangles: TriangleBuilds.Triangles,
    structure: AccelerationStructure,
    scratch_size: u64,
    is_built: bool = false,
    /// `BottomLevels.submitted` when last wanted.
    used_at: u64 = 0,

    /// Whether a new choice of the parts of `mesh` takes its place.
    fn isReplaced(level: *const Level, mesh: Mesh, submitted: u64) bool {
        return level.mesh.handle.id == mesh.handle.id and submitted - level.used_at > frames_kept;
    }

    fn holds(level: *const Level, mesh: Mesh, ranges: []const Range) bool {
        return level.mesh.handle.id == mesh.handle.id and Range.eql(level.triangles.ranges, ranges);
    }
};

gpa: std.mem.Allocator,
levels: std.ArrayList(Level) = .empty,
retired: Retired(AccelerationStructure) = .{},
builds: TriangleBuilds,
/// Frames submitted, as of `collect`.
submitted: u64 = 0,

pub fn init(gpa: std.mem.Allocator) BottomLevels {
    return .{ .gpa = gpa, .builds = .init(gpa) };
}

pub fn deinit(bottoms: *BottomLevels, context: *const Context, allocator: *GpuAllocator) void {
    for (bottoms.levels.items) |*level| {
        level.structure.deinit(context, allocator);
        bottoms.gpa.free(level.triangles.ranges);
    }
    bottoms.levels.deinit(bottoms.gpa);
    bottoms.retired.deinit(bottoms.gpa, context, allocator);
    bottoms.builds.deinit();
}

/// Gives up the structures of meshes destroyed since, and frees those no
/// frame in flight uses any more, `submitted` frames in.
pub fn collect(bottoms: *BottomLevels, context: *const Context, allocator: *GpuAllocator, meshes: *const Meshes, submitted: u64) std.mem.Allocator.Error!void {
    bottoms.submitted = submitted;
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
    bottoms.gpa.free(level.triangles.ranges);
}

/// The address of the structure holding `ranges` of `mesh`, whole triangles
/// inside it, whose data is `drawable`. A new one is built by the next `recordBuilds`.
pub fn get(bottoms: *BottomLevels, context: *const Context, allocator: *GpuAllocator, mesh: Mesh, drawable: Meshes.Drawable, ranges: []const Range) Error!vk.DeviceAddress {
    for (bottoms.levels.items) |*level| if (level.holds(mesh, ranges)) {
        level.used_at = bottoms.submitted;
        return level.structure.address;
    };
    try bottoms.retireReplaced(mesh);
    try bottoms.levels.ensureUnusedCapacity(bottoms.gpa, 1);
    const own_ranges = try bottoms.gpa.dupe(Range, ranges);
    errdefer bottoms.gpa.free(own_ranges);
    const triangles: TriangleBuilds.Triangles = .{
        .vertices = drawable.vertices,
        .indices = drawable.vertices + drawable.index_offset,
        .vertex_count = drawable.vertex_count,
        .ranges = own_ranges,
    };
    const sizes = try bottoms.builds.sizes(context, triangles, .still);
    const level: Level = .{
        .mesh = mesh,
        .triangles = triangles,
        .structure = try .init(context, allocator, .bottom_level_khr, sizes.acceleration_structure_size),
        .scratch_size = sizes.build_scratch_size,
        .used_at = bottoms.submitted,
    };
    bottoms.levels.appendAssumeCapacity(level);
    log.debug(.render, "ray tracing structure of mesh slot {d}, {d} parts: {d} KiB, {d} KiB in all", .{ mesh.handle.index(), ranges.len, level.structure.size / 1024, bottoms.totalSize() / 1024 });
    return level.structure.address;
}

/// Gives up the choices of the parts of `mesh` that nothing wanted for long,
/// so that a mesh whose parts keep changing does not pile them up.
fn retireReplaced(bottoms: *BottomLevels, mesh: Mesh) std.mem.Allocator.Error!void {
    var i: usize = 0;
    while (i < bottoms.levels.items.len) {
        if (bottoms.levels.items[i].isReplaced(mesh, bottoms.submitted)) try bottoms.retire(i, bottoms.submitted) else i += 1;
    }
}

/// Bytes the structures take.
fn totalSize(bottoms: *const BottomLevels) u64 {
    var total: u64 = 0;
    for (bottoms.levels.items) |*level| total += level.structure.size;
    return total;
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
        try bottoms.builds.record(vkd, command_buffer, level.triangles, .still, .build, level.structure.handle, at);
        at += std.mem.alignForward(u64, level.scratch_size, alignment);
        level.is_built = true;
    }
    return at != scratch;
}

const no_triangles: TriangleBuilds.Triangles = .{ .vertices = 0, .indices = 0, .vertex_count = 3, .ranges = &.{} };

test "a structure is found again only for the same mesh and parts" {
    const a: Mesh = .{ .handle = .{ .id = 1 } };
    const b: Mesh = .{ .handle = .{ .id = 2 } };
    const ranges = [_]Range{ .{ .first_index = 0, .index_count = 6 }, .{ .first_index = 6, .index_count = 3 } };
    var triangles = no_triangles;
    triangles.ranges = &ranges;
    const level: Level = .{ .mesh = a, .triangles = triangles, .structure = undefined, .scratch_size = 0 };
    try std.testing.expect(level.holds(a, &ranges));
    try std.testing.expect(!level.holds(b, &ranges));
    try std.testing.expect(!level.holds(a, ranges[0..1]));
}

test "only choices of the same mesh, long unused, make place for a new one" {
    const a: Mesh = .{ .handle = .{ .id = 1 } };
    const b: Mesh = .{ .handle = .{ .id = 2 } };
    const level: Level = .{ .mesh = a, .triangles = no_triangles, .structure = undefined, .scratch_size = 0, .used_at = 10 };
    try std.testing.expect(level.isReplaced(a, 11 + frames_kept));
    try std.testing.expect(!level.isReplaced(a, 10 + frames_kept));
    try std.testing.expect(!level.isReplaced(b, 11 + frames_kept));
}

test "scratch memory is set aside only for what is not built, aligned" {
    var levels = [_]Level{
        .{ .mesh = undefined, .triangles = no_triangles, .structure = undefined, .scratch_size = 100 },
        .{ .mesh = undefined, .triangles = no_triangles, .structure = undefined, .scratch_size = 129, .is_built = true },
        .{ .mesh = undefined, .triangles = no_triangles, .structure = undefined, .scratch_size = 129 },
    };
    var bottoms: BottomLevels = .init(std.testing.allocator);
    bottoms.levels = .initBuffer(&levels);
    bottoms.levels.items.len = levels.len;
    try std.testing.expectEqual(128 + 256, bottoms.scratchSize(128));
}
