//! What the shiny surfaces of the frame's scenes mirror by tracing rays:
//! for each scene, a structure of its moving things and what hides them,
//! and what `shaders/reflection_rays.slang` reads to shade them.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const AccelerationStructure = @import("AccelerationStructure.zig");
const BottomLevels = @import("BottomLevels.zig");
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const GpuTimers = @import("GpuTimers.zig");
const Meshes = @import("Meshes.zig");
const MeshPass = @import("MeshPass.zig");
const Retired = @import("Retired.zig").Retired;
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const TracedReflections = @import("../TracedReflections.zig");
const barrier = @import("barrier.zig");
const traced_things = @import("traced_things.zig");

const Mat4 = core.math.Mat4;
const TracedPart = traced_things.TracedPart;
const TracedThing = traced_things.TracedThing;

/// Only on a GPU that has ray queries (`PhysicalDevice.ray_queries`). Free
/// with `deinit` once the GPU is done with it. Main thread only.
pub const ReflectionRays = @This();

pub const Error = AccelerationStructure.Error || FrameArena.Error;

/// The fewest instances a scene's structure is made for.
const instances_min = 32;

/// The structure of one of a frame's scenes, kept for the scene in the same
/// place of the next frame, which overwrites it.
const TopLevel = struct {
    structure: AccelerationStructure,
    /// Instances it has room for.
    capacity: u32,
    scratch_size: u64,
};

/// One of the frame's scenes, using the top level of the same index.
const Scene = struct {
    instances: vk.DeviceAddress,
    instance_count: u32,
};

/// What a scene mirrors, for its constants.
pub const ForScene = struct {
    /// Of its `traced_things.TracedScene`; 0 when nothing in it moves.
    address: vk.DeviceAddress = 0,
    /// How many moving things it has.
    count: u32 = 0,
};

gpa: std.mem.Allocator,
settings: TracedReflections = .{},
/// Where scratch memory for each build must start.
scratch_alignment: u64,
bottoms: BottomLevels,
tops: std.ArrayList(TopLevel) = .empty,
scenes: std.ArrayList(Scene) = .empty,
scratch: ?GpuBuffer = null,
retired_structures: Retired(AccelerationStructure) = .{},
retired_buffers: Retired(GpuBuffer) = .{},
/// Those of the scene being prepared.
instances: std.ArrayList(vk.AccelerationStructureInstanceKHR) = .empty,
things: std.ArrayList(TracedThing) = .empty,
parts: std.ArrayList(TracedPart) = .empty,
ranges: std.ArrayList(BottomLevels.Range) = .empty,

pub fn init(gpa: std.mem.Allocator, context: *const Context) ReflectionRays {
    var structures: vk.PhysicalDeviceAccelerationStructurePropertiesKHR = undefined;
    structures.s_type = .physical_device_acceleration_structure_properties_khr;
    structures.p_next = null;
    var properties: vk.PhysicalDeviceProperties2 = .{ .p_next = &structures, .properties = undefined };
    context.instance.api().getPhysicalDeviceProperties2(context.gpu.handle, &properties);
    return .{
        .gpa = gpa,
        .bottoms = .init(gpa),
        .scratch_alignment = structures.min_acceleration_structure_scratch_offset_alignment,
    };
}

pub fn deinit(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator) void {
    const gpa = rays.gpa;
    rays.bottoms.deinit(context, allocator);
    for (rays.tops.items) |*top| top.structure.deinit(context, allocator);
    rays.tops.deinit(gpa);
    rays.scenes.deinit(gpa);
    if (rays.scratch) |*scratch| scratch.deinit(context, allocator);
    rays.retired_structures.deinit(gpa, context, allocator);
    rays.retired_buffers.deinit(gpa, context, allocator);
    rays.instances.deinit(gpa);
    rays.things.deinit(gpa);
    rays.parts.deinit(gpa);
    rays.ranges.deinit(gpa);
}

/// Forgets the last frame's scenes and frees what no frame in flight uses
/// any more. Call for every frame, after waiting for the fence of the one
/// about to record, `submitted` frames in.
pub fn begin(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, meshes: *const Meshes, submitted: u64) Error!void {
    rays.scenes.clearRetainingCapacity();
    rays.retired_structures.collect(context, allocator, submitted);
    rays.retired_buffers.collect(context, allocator, submitted);
    try rays.bottoms.collect(context, allocator, meshes, submitted);
    if (!rays.settings.on) try rays.clear(submitted);
}

/// Gives up all GPU memory.
fn clear(rays: *ReflectionRays, submitted: u64) Error!void {
    try rays.bottoms.clear(submitted);
    try rays.retired_structures.reserve(rays.gpa, rays.tops.items.len);
    for (rays.tops.items) |top| rays.retired_structures.add(top.structure, submitted);
    rays.tops.clearRetainingCapacity();
    try rays.dropScratch(submitted);
}

/// Lists what moves in `list`, whose mesh draws' data is at `draws` (from
/// `MeshPass.prepare`), as the frame's next scene. One where nothing does
/// costs no more.
pub fn prepareScene(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, arena: *FrameArena, meshes: *const Meshes, textures: *const Textures, list: *const DrawList, draws: vk.DeviceAddress, submitted: u64) Error!ForScene {
    rays.instances.clearRetainingCapacity();
    rays.things.clearRetainingCapacity();
    rays.parts.clearRetainingCapacity();
    for (list.meshes.items, 0..) |draw, i| {
        // A held thing is not where it seems to be.
        if (draw.layer != .scene) continue;
        const drawable = meshes.get(draw.mesh) orelse continue;
        try rays.addThing(context, allocator, textures, draw, drawable, draws + i * @sizeOf(MeshPass.DrawData));
    }
    if (rays.things.items.len == 0) return .{};
    if (list.world) |world| try rays.addBlocker(context, allocator, meshes, world);

    const instances = try arena.write(std.mem.sliceAsBytes(rays.instances.items));
    const count: u32 = @intCast(rays.instances.items.len);
    try rays.scenes.ensureUnusedCapacity(rays.gpa, 1);
    const top = try rays.topFor(context, allocator, rays.scenes.items.len, count, submitted);
    rays.scenes.appendAssumeCapacity(.{ .instances = instances.address, .instance_count = count });
    const scene: traced_things.TracedScene = .{
        .structure = top.structure.address,
        .distance_max = rays.settings.distance_max,
        .roughness_max = rays.settings.roughness_max,
        .bounces = rays.settings.bounces,
        .glass_masks = 0,
        .things = (try arena.write(std.mem.sliceAsBytes(rays.things.items))).address,
        .parts = (try arena.write(std.mem.sliceAsBytes(rays.parts.items))).address,
        .lights = 0,
    };
    return .{ .address = (try arena.write(std.mem.asBytes(&scene))).address, .count = @intCast(rays.things.items.len) };
}

/// Adds the solid parts of `draw`, unless it has none.
fn addThing(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, draw: DrawList.MeshDraw, drawable: Meshes.Drawable, data: vk.DeviceAddress) Error!void {
    const whole = [_]DrawList.Part{.{ .first_index = 0, .index_count = drawable.index_count }};
    const first_part = rays.parts.items.len;
    var double_sided = false;
    rays.ranges.clearRetainingCapacity();
    for (draw.parts orelse &whole) |part| {
        if (!traced_things.isSolid(part, drawable.index_count)) continue;
        // The pass drawing it logs a destroyed texture.
        var stale = false;
        try rays.ranges.append(rays.gpa, .{ .first_index = part.first_index, .index_count = part.index_count });
        try rays.parts.append(rays.gpa, .{ .material = .init(part.material, textures, &stale), .first_index = part.first_index });
        double_sided = double_sided or part.material.double_sided;
    }
    if (rays.ranges.items.len == 0) return;
    const structure = try rays.bottoms.get(context, allocator, draw.mesh, drawable, rays.ranges.items);
    try rays.instances.append(rays.gpa, traced_things.instanceOf(draw.transform, structure, @intCast(rays.things.items.len), .{ .moving = true }, double_sided));
    try rays.things.append(rays.gpa, .{
        .draw = data,
        .vertices = drawable.vertices,
        .indices = drawable.vertices + drawable.index_offset,
        .first_part = @intCast(first_part),
        .first_light = 0,
        .light_count = 0,
    });
}

fn addBlocker(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, meshes: *const Meshes, world: DrawList.World) Error!void {
    const mesh = world.blocker orelse return;
    const drawable = meshes.get(mesh) orelse return;
    const structure = try rays.bottoms.get(context, allocator, mesh, drawable, &.{.{ .first_index = 0, .index_count = drawable.index_count }});
    try rays.instances.append(rays.gpa, traced_things.instanceOf(.identity, structure, 0, .{ .blocker = true }, false));
}

/// The top level of the frame's scene `index`, with room for `count` instances.
fn topFor(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, index: usize, count: u32, submitted: u64) Error!*TopLevel {
    if (index < rays.tops.items.len and rays.tops.items[index].capacity >= count) return &rays.tops.items[index];
    const capacity = traced_things.grownCapacity(count, instances_min);
    var sizes: vk.AccelerationStructureBuildSizesInfoKHR = .{ .acceleration_structure_size = 0, .update_scratch_size = 0, .build_scratch_size = 0 };
    const geometry = instancesGeometry(0);
    context.device.api().getAccelerationStructureBuildSizesKHR(.device_khr, &topBuildInfo(&geometry, .null, 0), &.{capacity}, &sizes);
    try rays.tops.ensureUnusedCapacity(rays.gpa, 1);
    try rays.retired_structures.reserve(rays.gpa, 1);
    const top: TopLevel = .{
        .structure = try .init(context, allocator, .top_level_khr, sizes.acceleration_structure_size),
        .capacity = capacity,
        .scratch_size = sizes.build_scratch_size,
    };
    if (index == rays.tops.items.len) {
        rays.tops.appendAssumeCapacity(top);
    } else {
        rays.retired_structures.add(rays.tops.items[index].structure, submitted);
        rays.tops.items[index] = top;
    }
    return &rays.tops.items[index];
}

/// Readies the memory `record` builds with, once every scene is prepared.
pub fn readyScratch(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, submitted: u64) Error!void {
    if (rays.scenes.items.len == 0) return;
    var tops_size: u64 = 0;
    for (rays.tops.items[0..rays.scenes.items.len]) |top| tops_size += std.mem.alignForward(u64, top.scratch_size, rays.scratch_alignment);
    // The top levels are built after the bottom ones, in the same memory.
    const needed = @max(tops_size, rays.bottoms.scratchSize(rays.scratch_alignment)) + rays.scratch_alignment;
    if (rays.scratch) |scratch| if (traced_things.fitsScratch(scratch.allocation.size, needed)) return;
    try rays.dropScratch(submitted);
    rays.scratch = try .init(context, allocator, needed, .device_local, "ray tracing scratch");
}

fn dropScratch(rays: *ReflectionRays, submitted: u64) Error!void {
    const old = rays.scratch orelse return;
    try rays.retired_buffers.reserve(rays.gpa, 1);
    rays.retired_buffers.add(old, submitted);
    rays.scratch = null;
}

/// Builds the structures of the prepared scenes, ready for the fragment
/// stage of what is recorded after. Not inside a rendering.
pub fn record(rays: *ReflectionRays, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, timers: *GpuTimers) Error!void {
    if (rays.scenes.items.len == 0) return;
    const scratch = std.mem.alignForward(u64, rays.scratch.?.address, rays.scratch_alignment);
    // The last frame still reads the structures overwritten here, and wrote the same scratch memory.
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .fragment_shader = true, .acceleration_structure_build_khr = true },
        .src_access_mask = .{ .acceleration_structure_write_khr = true },
        .dst_stage_mask = .{ .acceleration_structure_build_khr = true },
        .dst_access_mask = .{ .acceleration_structure_read_khr = true, .acceleration_structure_write_khr = true },
    });
    if (try rays.bottoms.recordBuilds(vkd, command_buffer, scratch, rays.scratch_alignment)) {
        barrier.memory(vkd, command_buffer, .{
            .src_stage_mask = .{ .acceleration_structure_build_khr = true },
            .src_access_mask = .{ .acceleration_structure_write_khr = true },
            .dst_stage_mask = .{ .acceleration_structure_build_khr = true },
            .dst_access_mask = .{ .acceleration_structure_read_khr = true, .acceleration_structure_write_khr = true },
        });
    }
    timers.mark(vkd, command_buffer, "rays", "structures");
    var at = scratch;
    for (rays.scenes.items, rays.tops.items[0..rays.scenes.items.len]) |scene, top| {
        const geometry = instancesGeometry(scene.instances);
        const span: vk.AccelerationStructureBuildRangeInfoKHR = .{ .primitive_count = scene.instance_count, .primitive_offset = 0, .first_vertex = 0, .transform_offset = 0 };
        vkd.cmdBuildAccelerationStructuresKHR(command_buffer, &.{topBuildInfo(&geometry, top.structure.handle, at)}, &.{(&span)[0..1].ptr});
        at += std.mem.alignForward(u64, top.scratch_size, rays.scratch_alignment);
    }
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .acceleration_structure_build_khr = true },
        .src_access_mask = .{ .acceleration_structure_write_khr = true },
        .dst_stage_mask = .{ .fragment_shader = true },
        .dst_access_mask = .{ .acceleration_structure_read_khr = true },
    });
    timers.mark(vkd, command_buffer, "rays", "scene");
}

fn instancesGeometry(instances: vk.DeviceAddress) vk.AccelerationStructureGeometryKHR {
    return .{
        .geometry_type = .instances_khr,
        .geometry = .{ .instances = .{ .array_of_pointers = .false, .data = .{ .device_address = instances } } },
    };
}

fn topBuildInfo(geometry: *const vk.AccelerationStructureGeometryKHR, structure: vk.AccelerationStructureKHR, scratch: vk.DeviceAddress) vk.AccelerationStructureBuildGeometryInfoKHR {
    return .{
        .type = .top_level_khr,
        .flags = .{ .prefer_fast_trace_khr = true },
        .mode = .build_khr,
        .dst_acceleration_structure = structure,
        .geometry_count = 1,
        .p_geometries = geometry[0..1].ptr,
        .scratch_data = .{ .device_address = scratch },
    };
}
