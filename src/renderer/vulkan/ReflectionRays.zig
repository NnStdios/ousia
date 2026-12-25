//! What the shiny surfaces of the frame's scenes mirror by tracing rays:
//! for each scene, a structure of its moving things and of the map, or of
//! what hides them,
//! and what `shaders/reflection_rays.slang` reads to shade them.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const AccelerationStructure = @import("AccelerationStructure.zig");
const BottomLevels = @import("BottomLevels.zig");
const Context = @import("Context.zig");
const DeformedMeshes = @import("DeformedMeshes.zig");
const FrameArena = @import("FrameArena.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const GpuTimers = @import("GpuTimers.zig");
const Meshes = @import("Meshes.zig");
const MeshPass = @import("MeshPass.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const GpuProbe = @import("ReflectionProbeList.zig").GpuProbe;
const Retired = @import("Retired.zig").Retired;
const SkinnedPass = @import("SkinnedPass.zig");
const Textures = @import("Textures.zig");
const TriangleBuilds = @import("TriangleBuilds.zig");
const WorldPass = @import("WorldPass.zig");
const DrawList = @import("../DrawList.zig");
const DynamicLights = @import("../DynamicLights.zig");
const Frustum = @import("../Frustum.zig");
const Material = @import("../Material.zig");
const TracedReflections = @import("../TracedReflections.zig");
const barrier = @import("barrier.zig");
const traced_things = @import("traced_things.zig");

const Aabb = core.math.Aabb;
const TracedPart = traced_things.TracedPart;
const TracedThing = traced_things.TracedThing;

/// Only on a GPU that has ray queries (`PhysicalDevice.ray_queries`). Free
/// with `deinit` once the GPU is done with it. Main thread only.
pub const ReflectionRays = @This();

pub const Error = DeformedMeshes.Error || FrameArena.Error;

/// Rougher glass is not followed by rays; must match `traced_roughness_max` in `shaders/glass.slang`.
const glass_roughness_max: f32 = 0.1;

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

gpa: std.mem.Allocator,
settings: TracedReflections = .{},
/// Whether rays find the shadows of dynamic lights too; see `LightShadows.traced`.
shades_lights: bool = false,
/// Whether they find what is seen through glass too; see `Renderer.setTracedGlass`.
bends_glass: bool = false,
/// Where scratch memory for each build must start.
scratch_alignment: u64,
bottoms: BottomLevels,
deformed: DeformedMeshes,
tops: std.ArrayList(TopLevel) = .empty,
scenes: std.ArrayList(Scene) = .empty,
scratch: ?GpuBuffer = null,
retired_structures: Retired(AccelerationStructure) = .{},
retired_buffers: Retired(GpuBuffer) = .{},
/// Those of the scene being prepared.
instances: std.ArrayList(vk.AccelerationStructureInstanceKHR) = .empty,
things: std.ArrayList(TracedThing) = .empty,
parts: std.ArrayList(TracedPart) = .empty,
lights: std.ArrayList(DynamicLights.GpuLight) = .empty,
/// The glass and map there is any of.
masks: traced_things.Mask = .{},
ranges: std.ArrayList(TriangleBuilds.Range) = .empty,

pub fn init(gpa: std.mem.Allocator, context: *const Context) ReflectionRays {
    var structures: vk.PhysicalDeviceAccelerationStructurePropertiesKHR = undefined;
    structures.s_type = .physical_device_acceleration_structure_properties_khr;
    structures.p_next = null;
    var properties: vk.PhysicalDeviceProperties2 = .{ .p_next = &structures, .properties = undefined };
    context.instance.api().getPhysicalDeviceProperties2(context.gpu.handle, &properties);
    return .{
        .gpa = gpa,
        .bottoms = .init(gpa),
        .deformed = .init(gpa),
        .scratch_alignment = structures.min_acceleration_structure_scratch_offset_alignment,
    };
}

pub fn deinit(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator) void {
    const gpa = rays.gpa;
    rays.bottoms.deinit(context, allocator);
    rays.deformed.deinit(context, allocator);
    for (rays.tops.items) |*top| top.structure.deinit(context, allocator);
    rays.tops.deinit(gpa);
    rays.scenes.deinit(gpa);
    if (rays.scratch) |*scratch| scratch.deinit(context, allocator);
    rays.retired_structures.deinit(gpa, context, allocator);
    rays.retired_buffers.deinit(gpa, context, allocator);
    rays.instances.deinit(gpa);
    rays.things.deinit(gpa);
    rays.parts.deinit(gpa);
    rays.lights.deinit(gpa);
    rays.ranges.deinit(gpa);
}

/// Whether scenes may be prepared: not while what it computes with compiles
/// in the background, which the first call starts.
pub fn ready(rays: *ReflectionRays, builder: PipelineVariants.Builder) Error!bool {
    return rays.deformed.ready(builder);
}

/// Forgets the last frame's scenes and frees what no frame in flight uses
/// any more. Call for every frame, after waiting for the fence of the one
/// about to record, `submitted` frames in.
pub fn begin(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, meshes: *const Meshes, submitted: u64) Error!void {
    rays.scenes.clearRetainingCapacity();
    rays.retired_structures.collect(context, allocator, submitted);
    rays.retired_buffers.collect(context, allocator, submitted);
    try rays.bottoms.collect(context, allocator, meshes, submitted);
    try rays.deformed.begin(context, allocator, meshes, submitted);
    if (!rays.isWanted()) try rays.clear(submitted);
}

/// Whether there is anything to trace for.
pub fn isWanted(rays: *const ReflectionRays) bool {
    return rays.settings.on or rays.shades_lights or rays.bends_glass;
}

/// How rough what is drawn with the shaders that trace may be: with shadows to trace, everything.
pub fn roughnessMax(rays: *const ReflectionRays) f32 {
    if (rays.shades_lights) return std.math.inf(f32);
    return @max(if (rays.settings.on) rays.settings.roughness_max else 0, if (rays.bends_glass) glass_roughness_max else 0);
}

/// Gives up all GPU memory.
fn clear(rays: *ReflectionRays, submitted: u64) Error!void {
    try rays.bottoms.clear(submitted);
    try rays.deformed.clear(submitted);
    try rays.retired_structures.reserve(rays.gpa, rays.tops.items.len);
    for (rays.tops.items) |top| rays.retired_structures.add(top.structure, submitted);
    rays.tops.clearRetainingCapacity();
    try rays.dropScratch(submitted);
}

/// A scene as its passes draw it.
pub const Source = struct {
    list: *const DrawList,
    /// Of its mesh draws, from `MeshPass.prepare`.
    draws: vk.DeviceAddress,
    skinned: SkinnedPass.Prepared,
    frustum: Frustum,
    /// The camera's position.
    eye: core.math.Vec3,
    /// Those it draws with; each gets its `moving_count`.
    probes: []GpuProbe,
    /// What may light its things, seen by the camera or not.
    lights: []const DrawList.Light,
    /// How each of them shines; see `LightShadowPass.ForScene`.
    casts: []const DynamicLights.Cast,
};

/// Something that moves, as a pass draws it.
const Moving = struct {
    draw: DrawList.MeshDraw,
    drawable: Meshes.Drawable,
    /// World-space box around it.
    bounds: Aabb,
    /// Its `MeshPass.DrawData`.
    data: vk.DeviceAddress,
    /// Its joint matrices; null for a mesh that keeps its shape.
    joints: ?vk.DeviceAddress = null,
};

/// Lists what moves in `source`, and the map if it is mirrored too, near enough to what it draws to be mirrored,
/// as the frame's next scene. Gives the address of its
/// `traced_things.TracedScene`, or 0 without any, which costs no more.
pub fn prepareScene(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, arena: *FrameArena, meshes: *const Meshes, textures: *const Textures, source: Source, submitted: u64) Error!vk.DeviceAddress {
    rays.instances.clearRetainingCapacity();
    rays.things.clearRetainingCapacity();
    rays.parts.clearRetainingCapacity();
    rays.lights.clearRetainingCapacity();
    rays.masks = .{};
    // Shadows need maps too, for fog, so without those there are none to trace.
    const shades = rays.shades_lights and source.lights.len > 0 and source.casts.len > 0;
    if (!rays.settings.on and !shades and !rays.bends_glass) return 0;
    const list = source.list;
    for (list.meshes.items, 0..) |draw, i| {
        const drawable = meshes.get(draw.mesh) orelse continue;
        try rays.addThing(context, allocator, textures, source, .{
            .draw = draw,
            .drawable = drawable,
            .bounds = meshes.boundsOf(draw.mesh).?.placed(draw.transform),
            .data = source.draws + i * @sizeOf(MeshPass.DrawData),
        });
    }
    for (list.skinned.items, 0..) |skinned, i| {
        const drawable = meshes.get(skinned.draw.mesh) orelse continue;
        if (drawable.skin == 0) continue;
        const joints = list.joints.items[skinned.first_joint..][0..skinned.joint_count];
        try rays.addThing(context, allocator, textures, source, .{
            .draw = skinned.draw,
            .drawable = drawable,
            .bounds = meshes.boundsOf(skinned.draw.mesh).?.posed(skinned.draw.transform, joints),
            .data = source.skinned.draws + i * @sizeOf(MeshPass.DrawData),
            .joints = source.skinned.jointsOf(skinned),
        });
    }
    const shown_map = if (shades or rays.bends_glass or rays.settings.map) list.world else null;
    if (rays.things.items.len == 0 and shown_map == null) return 0;
    if (shown_map) |world| for ([_]bool{ false, true }) |double_sided| {
        try rays.addMap(context, allocator, meshes, textures, source, world, double_sided);
    };
    if (list.world) |world| {
        if (rays.settings.on and !rays.masks.map) try rays.addBlocker(context, allocator, meshes, world);
        try rays.addMapGlass(context, allocator, meshes, textures, world);
    }

    const has_glass = rays.masks.moving_glass or rays.masks.map_glass;
    if (rays.instances.items.len == 0 or !(rays.settings.on or shades or has_glass)) return 0;

    const instances = try arena.write(std.mem.sliceAsBytes(rays.instances.items));
    const count: u32 = @intCast(rays.instances.items.len);
    try rays.scenes.ensureUnusedCapacity(rays.gpa, 1);
    const top = try rays.topFor(context, allocator, rays.scenes.items.len, count, submitted);
    rays.scenes.appendAssumeCapacity(.{ .instances = instances.address, .instance_count = count });
    const scene: traced_things.TracedScene = .{
        .structure = top.structure.address,
        .distance_max = rays.settings.distance_max,
        .roughness_max = rays.settings.roughness_max,
        .bounces = if (rays.settings.on) rays.settings.bounces else 0,
        .masks = @as(u8, @bitCast(rays.masks)),
        .things = (try arena.write(std.mem.sliceAsBytes(rays.things.items))).address,
        .parts = (try arena.write(std.mem.sliceAsBytes(rays.parts.items))).address,
        .lights = (try arena.write(std.mem.sliceAsBytes(rays.lights.items))).address,
        .shades_lights = @intFromBool(shades),
        .bends_glass = @intFromBool(rays.bends_glass and has_glass),
    };
    return (try arena.write(std.mem.asBytes(&scene))).address;
}

/// Adds `moving`, unless nothing drawn could mirror it and it is in no light.
fn addThing(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, source: Source, moving: Moving) Error!void {
    const draw = moving.draw;
    const drawable = moving.drawable;
    // A held thing is not where it seems to be.
    if (draw.layer != .scene) return;
    const seen_from = traced_things.seenFrom(moving.bounds, rays.settings.distance_max);
    var picked: [traced_things.lights_max]*const DrawList.Light = undefined;
    const lights = traced_things.pickLights(source.lights, moving.bounds, &picked);
    const is_mirrored = (rays.settings.on or rays.bends_glass) and source.frustum.intersects(seen_from);
    if (!is_mirrored and !(rays.shades_lights and lights.len > 0)) return;

    const whole = [_]DrawList.Part{.{ .first_index = 0, .index_count = drawable.index_count }};
    const first_part = rays.parts.items.len;
    var mask: traced_things.Mask = .{};
    var double_sided = false;
    rays.ranges.clearRetainingCapacity();
    for (draw.parts orelse &whole) |part| {
        const range = traced_things.rangeOf(part.first_index, part.index_count, part.material, drawable.index_count) orelse continue;
        switch (range.kind) {
            .solid, .cut_out => mask.moving = true,
            .glass => mask.moving_glass = true,
        }
        double_sided = double_sided or part.material.double_sided;
        try rays.addPart(textures, range, part.material, .{});
    }
    if (rays.ranges.items.len == 0) return;
    if (mask.moving_glass) rays.masks.moving_glass = true;
    if (is_mirrored) traced_things.countFor(source.probes, seen_from);

    const met: DeformedMeshes.Posed = if (moving.joints) |joints|
        try rays.deformed.get(context, allocator, draw.mesh, drawable, rays.ranges.items, joints)
    else
        .{ .structure = try rays.bottoms.get(context, allocator, draw.mesh, drawable, rays.ranges.items), .vertices = drawable.vertices };
    try rays.instances.append(rays.gpa, traced_things.instanceOf(draw.transform, met.structure, @intCast(rays.things.items.len), mask, double_sided));
    const first_light = rays.lights.items.len;
    try rays.addLights(source, lights);
    try rays.things.append(rays.gpa, .{
        .draw = moving.data,
        .vertices = met.vertices,
        .indices = drawable.vertices + drawable.index_offset,
        .first_part = @intCast(first_part),
        .first_light = @intCast(first_light),
        .light_count = @intCast(lights.len),
    });
}

/// Adds `lights`, which are among those of `source`.
fn addLights(rays: *ReflectionRays, source: Source, lights: []const *const DrawList.Light) std.mem.Allocator.Error!void {
    for (lights) |light| {
        const index = (@intFromPtr(light) - @intFromPtr(source.lights.ptr)) / @sizeOf(DrawList.Light);
        try rays.lights.append(rays.gpa, DynamicLights.gpuLight(light.*, .of(source.casts, index)));
    }
}

fn addPart(rays: *ReflectionRays, textures: *const Textures, range: TriangleBuilds.Range, material: *const Material, lightmaps: WorldPass.LightmapSlots) std.mem.Allocator.Error!void {
    // The pass drawing it logs a destroyed texture.
    var stale = false;
    try rays.ranges.append(rays.gpa, range);
    try rays.parts.append(rays.gpa, .of(range, material, .init(&material.withoutSubsurface(), textures, &stale), lightmaps));
}

fn addBlocker(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, meshes: *const Meshes, world: DrawList.World) Error!void {
    const mesh = world.blocker orelse return;
    const drawable = meshes.get(mesh) orelse return;
    const structure = try rays.bottoms.get(context, allocator, mesh, drawable, &.{.{ .first_index = 0, .index_count = drawable.index_count }});
    try rays.instances.append(rays.gpa, traced_things.instanceOf(.identity, structure, 0, .{ .blocker = true }, false));
}

/// Adds the solid surfaces of `world`, those showing both their sides or the
/// others, to be mirrored themselves.
fn addMap(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, meshes: *const Meshes, textures: *const Textures, source: Source, world: DrawList.World, double_sided: bool) Error!void {
    const drawable = meshes.get(world.mesh) orelse return;
    const first_part = rays.parts.items.len;
    rays.ranges.clearRetainingCapacity();
    for (world.surfaces) |*surface| {
        if (surface.material.double_sided != double_sided) continue;
        const range = traced_things.rangeOf(surface.first_index, surface.index_count, surface.material, drawable.index_count) orelse continue;
        if (range.kind == .glass) continue;
        try rays.addPart(textures, range, surface.material, .of(surface, textures));
    }
    if (rays.ranges.items.len == 0) return;
    rays.masks.map = rays.settings.map or rays.bends_glass;
    const structure = try rays.bottoms.get(context, allocator, world.mesh, drawable, rays.ranges.items);
    try rays.instances.append(rays.gpa, traced_things.instanceOf(.identity, structure, @intCast(rays.things.items.len), .{ .map = true }, double_sided));
    var picked: [traced_things.map_lights_max]*const DrawList.Light = undefined;
    const seen: Aabb = .{ .min = source.eye, .max = source.eye };
    const lights = traced_things.pickLights(source.lights, traced_things.seenFrom(seen, rays.settings.distance_max), &picked);
    const first_light = rays.lights.items.len;
    try rays.addLights(source, lights);
    try rays.things.append(rays.gpa, .{
        .draw = 0,
        .vertices = drawable.vertices,
        .indices = drawable.vertices + drawable.index_offset,
        .first_part = @intCast(first_part),
        .first_light = @intCast(first_light),
        .light_count = @intCast(lights.len),
        .is_map = 1,
    });
}

/// Adds the surfaces of `world` that let light through, which tint what is
/// mirrored behind them.
fn addMapGlass(rays: *ReflectionRays, context: *const Context, allocator: *GpuAllocator, meshes: *const Meshes, textures: *const Textures, world: DrawList.World) Error!void {
    const drawable = meshes.get(world.mesh) orelse return;
    const first_part = rays.parts.items.len;
    rays.ranges.clearRetainingCapacity();
    for (world.surfaces) |surface| {
        if (!surface.material.letsLightThrough()) continue;
        const range = traced_things.rangeOf(surface.first_index, surface.index_count, surface.material, drawable.index_count) orelse continue;
        try rays.addPart(textures, range, surface.material, .{});
    }
    if (rays.ranges.items.len == 0) return;
    rays.masks.map_glass = true;
    const structure = try rays.bottoms.get(context, allocator, world.mesh, drawable, rays.ranges.items);
    try rays.instances.append(rays.gpa, traced_things.instanceOf(.identity, structure, @intCast(rays.things.items.len), .{ .map_glass = true }, false));
    try rays.things.append(rays.gpa, .{
        // No hit is shaded on it, so it has no lights.
        .draw = 0,
        .vertices = drawable.vertices,
        .indices = drawable.vertices + drawable.index_offset,
        .first_part = @intCast(first_part),
        .first_light = 0,
        .light_count = 0,
        .is_map = 1,
    });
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
    rays.deformed.chooseRebuild();
    var tops_size: u64 = 0;
    for (rays.tops.items[0..rays.scenes.items.len]) |top| tops_size += std.mem.alignForward(u64, top.scratch_size, rays.scratch_alignment);
    // The top levels are built after the bottom ones, in the same memory.
    const bottoms_size = rays.bottoms.scratchSize(rays.scratch_alignment) + rays.deformed.scratchSize(rays.scratch_alignment);
    const needed = @max(tops_size, bottoms_size) + rays.scratch_alignment;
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
    // The last frame still reads the vertices and structures overwritten here, and wrote the same scratch memory.
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true, .fragment_shader = true, .acceleration_structure_build_khr = true },
        .src_access_mask = .{ .shader_storage_write = true, .acceleration_structure_write_khr = true },
        .dst_stage_mask = .{ .compute_shader = true, .acceleration_structure_build_khr = true },
        .dst_access_mask = .{ .shader_storage_write = true, .acceleration_structure_read_khr = true, .acceleration_structure_write_khr = true },
    });
    const any_posed = rays.deformed.recordPosing(vkd, command_buffer);
    if (any_posed) {
        barrier.memory(vkd, command_buffer, .{
            .src_stage_mask = .{ .compute_shader = true },
            .src_access_mask = .{ .shader_storage_write = true },
            .dst_stage_mask = .{ .acceleration_structure_build_khr = true, .fragment_shader = true },
            .dst_access_mask = .{ .shader_read = true },
        });
        timers.mark(vkd, command_buffer, "rays", "skinning");
    }
    const deformed_scratch = scratch + rays.bottoms.scratchSize(rays.scratch_alignment);
    const any_built = try rays.bottoms.recordBuilds(vkd, command_buffer, scratch, rays.scratch_alignment);
    try rays.deformed.recordBuilds(vkd, command_buffer, deformed_scratch, rays.scratch_alignment);
    if (any_posed or any_built) {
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
