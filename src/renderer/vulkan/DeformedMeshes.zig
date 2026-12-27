//! Skinned meshes as rays meet them: each one drawn gets a copy of its
//! vertices, posed on the GPU every frame (`shaders/skinning.slang`), and a
//! structure of them, refitted as they move.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const AccelerationStructure = @import("AccelerationStructure.zig");
const ComputePipeline = @import("ComputePipeline.zig");
const ComputePrograms = @import("ComputePrograms.zig").ComputePrograms;
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const Meshes = @import("Meshes.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const Retired = @import("Retired.zig").Retired;
const TriangleBuilds = @import("TriangleBuilds.zig");
const Mesh = @import("../Mesh.zig");

const log = core.log;

/// Owns the copies and their structures; free with `deinit` once the GPU is
/// done with them. Main thread only.
pub const DeformedMeshes = @This();

pub const Error = AccelerationStructure.Error || ComputePipeline.Error;

/// Refits before a structure is built anew, as each leaves it slower to trace.
const refits_max = 120;
/// Frames a copy no draw wants is kept.
const frames_kept = 120;
/// Must match `skinning_group_size` in `shaders/skinning.slang`.
const group_size = 64;

/// Must match `SkinningConstants` in `shaders/skinning.slang`.
const Constants = extern struct {
    vertices: vk.DeviceAddress,
    skin: vk.DeviceAddress,
    joints: vk.DeviceAddress,
    posed: vk.DeviceAddress,
    vertex_count: u32,
    padding: u32 = 0,
};

/// A draw has no identity from frame to frame, so a copy goes to the draws
/// of its mesh in their order. One that gets another's is only refitted
/// further than it had to be.
const Copy = struct {
    mesh: Mesh,
    vertices: GpuBuffer,
    /// Those in `vertices`; its ranges are owned.
    triangles: TriangleBuilds.Triangles,
    structure: AccelerationStructure,
    build_scratch_size: u64,
    refit_scratch_size: u64,
    /// How `vertices` are written this frame.
    posing: Constants,
    /// `DeformedMeshes.frame` when last wanted.
    used_at: u64,
    /// Since it was last built; null before it is.
    refits: ?u32 = null,
    /// What this frame does to `structure`.
    mode: TriangleBuilds.Mode = .build,

    fn scratchSize(copy: *const Copy) u64 {
        return switch (copy.mode) {
            .build => copy.build_scratch_size,
            .refit => copy.refit_scratch_size,
        };
    }
};

/// What rays and what shades their hits need of a posed mesh.
pub const Posed = struct {
    structure: vk.DeviceAddress,
    /// In mesh space, as `Mesh.Vertex`.
    vertices: vk.DeviceAddress,
};

gpa: std.mem.Allocator,
programs: ComputePrograms(enum { pose }, Constants) = .{ .spirv = &shaders.skinning, .name = "skinning" },
copies: std.ArrayList(Copy) = .empty,
/// Counts `begin`s, also of frames given up before they were submitted.
frame: u64 = 0,
retired_structures: Retired(AccelerationStructure) = .{},
retired_vertices: Retired(GpuBuffer) = .{},
builds: TriangleBuilds,

pub fn init(gpa: std.mem.Allocator) DeformedMeshes {
    return .{ .gpa = gpa, .builds = .init(gpa) };
}

pub fn deinit(deformed: *DeformedMeshes, context: *const Context, allocator: *GpuAllocator) void {
    for (deformed.copies.items) |*copy| {
        copy.structure.deinit(context, allocator);
        copy.vertices.deinit(context, allocator);
        deformed.gpa.free(copy.triangles.ranges);
    }
    deformed.copies.deinit(deformed.gpa);
    deformed.retired_structures.deinit(deformed.gpa, context, allocator);
    deformed.retired_vertices.deinit(deformed.gpa, context, allocator);
    deformed.builds.deinit();
    deformed.programs.deinit(&context.device);
}

/// Whether `get` may be called: not while the pipeline compiles in the
/// background, which the first call starts.
pub fn ready(deformed: *DeformedMeshes, builder: PipelineVariants.Builder) ComputePipeline.Error!bool {
    return deformed.programs.readyLater(builder);
}

/// Begins a frame wanting no copy yet, gives up those of destroyed meshes
/// and those not wanted for long, and frees what no frame in flight uses any
/// more, `submitted` frames in.
pub fn begin(deformed: *DeformedMeshes, context: *const Context, allocator: *GpuAllocator, meshes: *const Meshes, submitted: u64) std.mem.Allocator.Error!void {
    deformed.frame += 1;
    deformed.retired_structures.collect(context, allocator, submitted);
    deformed.retired_vertices.collect(context, allocator, submitted);
    var i: usize = 0;
    while (i < deformed.copies.items.len) {
        const copy = &deformed.copies.items[i];
        if (meshes.get(copy.mesh) != null and !isForgotten(copy.used_at, deformed.frame)) {
            i += 1;
        } else try deformed.retire(i, submitted);
    }
}

fn isForgotten(used_at: u64, frame: u64) bool {
    return frame - used_at > frames_kept;
}

/// Gives up every copy, wanted until `submitted` frames in.
pub fn clear(deformed: *DeformedMeshes, submitted: u64) std.mem.Allocator.Error!void {
    while (deformed.copies.items.len > 0) try deformed.retire(deformed.copies.items.len - 1, submitted);
}

fn retire(deformed: *DeformedMeshes, index: usize, submitted: u64) std.mem.Allocator.Error!void {
    try deformed.retired_structures.reserve(deformed.gpa, 1);
    try deformed.retired_vertices.reserve(deformed.gpa, 1);
    const copy = deformed.copies.swapRemove(index);
    deformed.retired_structures.add(copy.structure, submitted);
    deformed.retired_vertices.add(copy.vertices, submitted);
    deformed.gpa.free(copy.triangles.ranges);
}

/// `ranges` of `mesh`, whole triangles inside it, whose data is `drawable`
/// with skin weights, posed this frame by the joint matrices at `joints`.
/// Each pose of a frame gets a copy of its own, written by the next
/// `recordPosing`; asking for one again, as for another eye, gives the same.
pub fn get(deformed: *DeformedMeshes, context: *const Context, allocator: *GpuAllocator, mesh: Mesh, drawable: Meshes.Drawable, ranges: []const TriangleBuilds.Range, joints: vk.DeviceAddress) Error!Posed {
    if (deformed.posed(mesh, ranges, joints)) |copy| return .{ .structure = copy.structure.address, .vertices = copy.vertices.address };
    const copy = deformed.unused(mesh, ranges) orelse try deformed.create(context, allocator, mesh, drawable, ranges);
    copy.used_at = deformed.frame;
    copy.posing.joints = joints;
    copy.mode = if (copy.refits == null) .build else .refit;
    return .{ .structure = copy.structure.address, .vertices = copy.vertices.address };
}

/// The copy this frame already poses so.
fn posed(deformed: *DeformedMeshes, mesh: Mesh, ranges: []const TriangleBuilds.Range, joints: vk.DeviceAddress) ?*Copy {
    for (deformed.copies.items) |*copy| {
        if (copy.used_at != deformed.frame or copy.posing.joints != joints or copy.mesh.handle.id != mesh.handle.id) continue;
        if (TriangleBuilds.Range.eql(copy.triangles.ranges, ranges)) return copy;
    }
    return null;
}

/// A copy no draw of this frame has yet.
fn unused(deformed: *DeformedMeshes, mesh: Mesh, ranges: []const TriangleBuilds.Range) ?*Copy {
    for (deformed.copies.items) |*copy| {
        if (copy.used_at == deformed.frame or copy.mesh.handle.id != mesh.handle.id) continue;
        if (TriangleBuilds.Range.eql(copy.triangles.ranges, ranges)) return copy;
    }
    return null;
}

fn create(deformed: *DeformedMeshes, context: *const Context, allocator: *GpuAllocator, mesh: Mesh, drawable: Meshes.Drawable, ranges: []const TriangleBuilds.Range) Error!*Copy {
    try deformed.copies.ensureUnusedCapacity(deformed.gpa, 1);
    const own_ranges = try deformed.gpa.dupe(TriangleBuilds.Range, ranges);
    errdefer deformed.gpa.free(own_ranges);
    const size = @as(u64, drawable.vertex_count) * @sizeOf(Mesh.Vertex);
    var vertices: GpuBuffer = try .initFor(context, allocator, size, .device_local, .{ .acceleration_structure_build_input_read_only_khr = true }, "posed vertices");
    errdefer vertices.deinit(context, allocator);
    const triangles: TriangleBuilds.Triangles = .{
        .vertices = vertices.address,
        .indices = drawable.vertices + drawable.index_offset,
        .vertex_count = drawable.vertex_count,
        .ranges = own_ranges,
    };
    const sizes = try deformed.builds.sizes(context, triangles, .deforming);
    const structure: AccelerationStructure = try .init(context, allocator, .bottom_level_khr, sizes.acceleration_structure_size);
    deformed.copies.appendAssumeCapacity(.{
        .mesh = mesh,
        .vertices = vertices,
        .triangles = triangles,
        .structure = structure,
        .build_scratch_size = sizes.build_scratch_size,
        .refit_scratch_size = sizes.update_scratch_size,
        .posing = .{ .vertices = drawable.vertices, .skin = drawable.skin, .joints = 0, .posed = vertices.address, .vertex_count = drawable.vertex_count },
        .used_at = deformed.frame,
    });
    log.debug(.render, "posed copy {d} of mesh slot {d}: {d} KiB of vertices, {d} KiB of ray tracing structure", .{ deformed.copies.items.len, mesh.handle.index(), size / 1024, structure.size / 1024 });
    return &deformed.copies.items[deformed.copies.items.len - 1];
}

/// Has one of this frame's copies built anew, if one was refitted often
/// enough. Only one, so frames stay alike. Once every `get` of the frame is done.
pub fn chooseRebuild(deformed: *DeformedMeshes) void {
    var oldest: ?*Copy = null;
    for (deformed.copies.items) |*copy| {
        if (copy.used_at != deformed.frame) continue;
        const refits = copy.refits orelse continue;
        if (refits < refits_max) continue;
        if (oldest == null or refits > oldest.?.refits.?) oldest = copy;
    }
    if (oldest) |copy| copy.mode = .build;
}

/// Scratch memory `recordBuilds` wants, each build's starting at a multiple
/// of `alignment`; `chooseRebuild` first.
pub fn scratchSize(deformed: *const DeformedMeshes, alignment: u64) u64 {
    var total: u64 = 0;
    for (deformed.copies.items) |*copy| {
        if (copy.used_at == deformed.frame) total += std.mem.alignForward(u64, copy.scratchSize(), alignment);
    }
    return total;
}

/// Records posing this frame's copies. Whether there are any.
pub fn recordPosing(deformed: *const DeformedMeshes, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) bool {
    var any = false;
    for (deformed.copies.items) |*copy| {
        if (copy.used_at != deformed.frame) continue;
        const groups = std.math.divCeil(u32, copy.posing.vertex_count, group_size) catch unreachable;
        deformed.programs.dispatch(vkd, command_buffer, .pose, &copy.posing, groups);
        any = true;
    }
    return any;
}

/// Records fitting the structures to what `recordPosing` wrote, using the
/// scratch memory at `scratch`.
pub fn recordBuilds(deformed: *DeformedMeshes, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, scratch: vk.DeviceAddress, alignment: u64) std.mem.Allocator.Error!void {
    var at = scratch;
    for (deformed.copies.items) |*copy| {
        if (copy.used_at != deformed.frame) continue;
        try deformed.builds.record(vkd, command_buffer, copy.triangles, .deforming, copy.mode, copy.structure.handle, at);
        at += std.mem.alignForward(u64, copy.scratchSize(), alignment);
        copy.refits = switch (copy.mode) {
            .build => 0,
            .refit => copy.refits.? + 1,
        };
    }
}

comptime {
    std.debug.assert(@sizeOf(Constants) == 40);
}

const testing = std.testing;

fn testCopy(id: u32, used_at: u64, refits: ?u32) Copy {
    return .{
        .mesh = .{ .handle = .{ .id = id } },
        .vertices = undefined,
        .triangles = .{ .vertices = 0, .indices = 0, .vertex_count = 3, .ranges = &.{} },
        .structure = undefined,
        .build_scratch_size = 1000,
        .refit_scratch_size = 100,
        .posing = undefined,
        .used_at = used_at,
        .refits = refits,
        .mode = if (refits == null) .build else .refit,
    };
}

fn testMeshes(copies: []Copy, frame: u64) DeformedMeshes {
    var deformed: DeformedMeshes = .init(testing.allocator);
    deformed.copies = .initBuffer(copies);
    deformed.copies.items.len = copies.len;
    deformed.frame = frame;
    return deformed;
}

test "draws of a mesh get its copies in turn, each once a frame" {
    var copies = [_]Copy{ testCopy(1, 4, 0), testCopy(2, 4, 0), testCopy(1, 4, 0) };
    var deformed = testMeshes(&copies, 5);
    const a: Mesh = .{ .handle = .{ .id = 1 } };
    const first = deformed.unused(a, &.{}).?;
    try testing.expectEqual(&copies[0], first);
    first.used_at = 5;
    const second = deformed.unused(a, &.{}).?;
    try testing.expectEqual(&copies[2], second);
    second.used_at = 5;
    try testing.expectEqual(null, deformed.unused(a, &.{}));
    try testing.expectEqual(null, deformed.unused(.{ .handle = .{ .id = 2 } }, &.{.{ .first_index = 0, .index_count = 3 }}));
    // The next frame begins anew.
    deformed.frame = 6;
    try testing.expectEqual(&copies[0], deformed.unused(a, &.{}).?);
}

test "a pose asked for again in a frame is the copy that has it" {
    var copies = [_]Copy{ testCopy(1, 5, 0), testCopy(1, 5, 0), testCopy(1, 4, 0) };
    for (&copies, [_]vk.DeviceAddress{ 64, 128, 192 }) |*copy, joints| copy.posing.joints = joints;
    var deformed = testMeshes(&copies, 5);
    const a: Mesh = .{ .handle = .{ .id = 1 } };
    try testing.expectEqual(&copies[1], deformed.posed(a, &.{}, 128).?);
    try testing.expectEqual(null, deformed.posed(.{ .handle = .{ .id = 2 } }, &.{}, 128));
    // That one is the last frame's, whose memory is used again.
    try testing.expectEqual(null, deformed.posed(a, &.{}, 192));
}

test "a frame builds anew only the drawn copy refitted most" {
    var copies = [_]Copy{ testCopy(1, 9, refits_max), testCopy(1, 9, refits_max + 3), testCopy(1, 8, refits_max + 9), testCopy(1, 9, 2) };
    var deformed = testMeshes(&copies, 9);
    deformed.chooseRebuild();
    try testing.expectEqual(.refit, copies[0].mode);
    try testing.expectEqual(.build, copies[1].mode);
    try testing.expectEqual(.refit, copies[2].mode);
    try testing.expectEqual(.refit, copies[3].mode);
    try testing.expectEqual(128 + 1024 + 128, deformed.scratchSize(128));
}

test "a copy is kept a while after its last draw" {
    try testing.expect(!isForgotten(7, 7 + frames_kept));
    try testing.expect(isForgotten(7, 8 + frames_kept));
}
