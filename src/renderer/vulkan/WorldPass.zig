//! Draws a draw list's static world: its surfaces that the camera can see,
//! one indexed draw each, textured and lightmapped through the bindless set
//! and depth-tested with reverse depth. Reads the scene constants `scene_constants` writes.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Meshes = @import("Meshes.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Frustum = @import("../Frustum.zig");
const Material = @import("../Material.zig");

const log = core.log;

/// Owns its pipelines; free with `deinit` once the GPU is done with them.
/// Main thread only.
pub const WorldPass = @This();

/// Must match `DrawConstants` in `shaders/world.slang`.
const DrawConstants = extern struct {
    material: MaterialConstants,
    vertices: vk.DeviceAddress,
    scene: vk.DeviceAddress,
    /// 0 when the surface has no lightmap.
    lightmap: u32,
    padding: u32 = 0,
};

/// Surfaces with an alpha cutoff are drawn apart because a shader that can
/// discard loses early depth rejection (measured at about 10% of a frame),
/// and detailed materials because the parts of OpenPBR few materials use cost
/// the others about as much.
const Variant = enum {
    plain,
    masked,
    detailed,
    detailed_masked,

    fn of(material: *const Material) Variant {
        const masked = material.alpha_cutoff > 0;
        if (MaterialConstants.isDetailed(material)) return if (masked) .detailed_masked else .detailed;
        return if (masked) .masked else .plain;
    }

    fn fragmentEntry(variant: Variant) [:0]const u8 {
        return switch (variant) {
            .plain => "fragmentMain",
            .masked => "fragmentMasked",
            .detailed => "fragmentDetailed",
            .detailed_masked => "fragmentDetailedMasked",
        };
    }
};

variants: std.EnumArray(Variant, PipelineVariants) = .initFill(.{}),
/// Each set once its problem was logged, so a bad list does not flood the log.
warned_stale_mesh: bool = false,
warned_stale_texture: bool = false,
warned_stale_lightmap: bool = false,
warned_bad_surface: bool = false,

/// Frees the pipelines. The GPU must be done with them.
pub fn deinit(pass: *WorldPass, builder: PipelineVariants.Builder) void {
    for (&pass.variants.values) |*variants| variants.free(builder);
}

/// One pipeline per kind of surface.
pub const Pipelines = std.EnumArray(Variant, Pipeline);

/// The pipelines for targets like `key`, built if they are the first.
pub fn pipelinesFor(pass: *WorldPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key) PipelineVariants.Error!Pipelines {
    var pipelines: Pipelines = undefined;
    for (std.enums.values(Variant)) |variant| {
        pipelines.set(variant, try pass.variants.getPtr(variant).get(builder, key, pipelineDesc(variant, key)));
    }
    return pipelines;
}

/// Adds the pipelines for targets like `key` to `warm_up`.
pub fn warmUp(pass: *const WorldPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    for (std.enums.values(Variant)) |variant| {
        try pass.variants.getPtrConst(variant).warmUp(builder, key, pipelineDesc(variant, key), warm_up);
    }
}

fn pipelineDesc(variant: Variant, key: PipelineVariants.Key) Pipeline.Desc {
    return .{
        .spirv = &shaders.world,
        .vertex_entry = "vertexMain",
        .fragment_entry = key.sceneEntry(variant.fragmentEntry()),
        .depth_test = true,
        .dynamic_cull_mode = true,
        // A face whose (b - a) x (c - a) points at the camera winds clockwise on screen.
        .front_face = .clockwise,
        .push_constant_size = @sizeOf(DrawConstants),
        .push_constant_stages = push_constant_stages,
        .name = "world",
    };
}

/// Records `world`'s surfaces that `frustum` may see, with the scene at
/// `scene` (from `scene_constants.write`), drawn into `viewport` and clipped to
/// `scissor`. A destroyed mesh draws nothing, a destroyed texture reads
/// as absent, and a destroyed lightmap draws with the fixed light (each logged once).
pub fn record(
    pass: *WorldPass,
    pipelines: Pipelines,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    world: DrawList.World,
    scene: vk.DeviceAddress,
    frustum: Frustum,
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
) void {
    const mesh = meshes.get(world.mesh) orelse {
        warnOnce(&pass.warned_stale_mesh, "a draw list's world used a destroyed mesh; skipping it (logged once)");
        return;
    };
    vkd.cmdSetViewport(command_buffer, 0, &.{viewport});
    vkd.cmdSetScissor(command_buffer, 0, &.{scissor});
    vkd.cmdBindIndexBuffer(command_buffer, mesh.buffer, mesh.index_offset, .uint32);
    for (std.enums.values(Variant)) |variant| {
        pass.recordSurfaces(vkd, command_buffer, pipelines.get(variant), variant, mesh, textures, world.surfaces, scene, frustum);
    }
}

/// Records the `variant` ones of `surfaces` with `pipeline`.
fn recordSurfaces(
    pass: *WorldPass,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    pipeline: Pipeline,
    variant: Variant,
    mesh: Meshes.Drawable,
    textures: *const Textures,
    surfaces: []const DrawList.World.Surface,
    scene: vk.DeviceAddress,
    frustum: Frustum,
) void {
    var bound = false;
    for (surfaces) |surface| {
        if (Variant.of(surface.material) != variant) continue;
        if (@as(u64, surface.first_index) + surface.index_count > mesh.index_count) {
            warnOnce(&pass.warned_bad_surface, "a world surface reaches past its mesh's indices; skipping it (logged once)");
            continue;
        }
        if (!frustum.intersects(surface.bounds)) continue;
        if (!bound) {
            vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
            vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline.layout, 0, &.{textures.set}, null);
            bound = true;
        }
        const lightmap = if (surface.lightmap == null) 0 else textures.descriptorIndex(surface.lightmap) orelse lightmap: {
            warnOnce(&pass.warned_stale_lightmap, "a world surface used a destroyed lightmap; lighting it with the fixed light (logged once)");
            break :lightmap 0;
        };
        var stale = false;
        const constants: DrawConstants = .{
            .material = .init(surface.material, textures, &stale),
            .vertices = mesh.vertices,
            .scene = scene,
            .lightmap = lightmap,
        };
        if (stale) warnOnce(&pass.warned_stale_texture, "a world surface used a destroyed texture; drawing without it (logged once)");
        vkd.cmdSetCullMode(command_buffer, MaterialConstants.cullMode(surface.material));
        vkd.cmdPushConstants(command_buffer, pipeline.layout, push_constant_stages, 0, @sizeOf(DrawConstants), &constants);
        vkd.cmdDrawIndexed(command_buffer, surface.index_count, 1, surface.first_index, 0, 0);
    }
}

/// The fragment stage reads the scene's dynamic lights.
const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

fn warnOnce(warned: *bool, comptime message: []const u8) void {
    if (warned.*) return;
    log.warn(.render, message, .{});
    warned.* = true;
}

comptime {
    std.debug.assert(@offsetOf(DrawConstants, "vertices") == @sizeOf(MaterialConstants) and @offsetOf(DrawConstants, "lightmap") == @sizeOf(MaterialConstants) + 16);
}
