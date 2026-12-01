//! Draws a draw list's static world: its surfaces that the camera can see,
//! one indexed draw each, textured and lightmapped through the bindless set
//! and depth-tested with reverse depth. Reads the scene constants `SceneConstants` writes.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const Device = @import("Device.zig");
const DepthBuffer = @import("DepthBuffer.zig");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Meshes = @import("Meshes.zig");
const Pipeline = @import("Pipeline.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Frustum = @import("../Frustum.zig");

const log = core.log;

/// Owns the pipeline; free with `deinit` once the GPU is done with it.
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

/// Built with the first swapchain, since it needs the swapchain's format.
pipeline: ?Pipeline = null,
/// For surfaces with an alpha cutoff, drawn apart because a shader that can
/// discard loses early depth rejection (measured at about 10% of a frame).
masked_pipeline: ?Pipeline = null,
/// Each set once its problem was logged, so a bad list does not flood the log.
warned_stale_mesh: bool = false,
warned_stale_texture: bool = false,
warned_stale_lightmap: bool = false,
warned_bad_surface: bool = false,

/// Frees the pipeline. The GPU must be done with it.
pub fn deinit(pass: *WorldPass, device: *const Device) void {
    if (pass.pipeline) |*pipeline| pipeline.deinit(device);
    if (pass.masked_pipeline) |*pipeline| pipeline.deinit(device);
}

/// (Re)builds the pipeline when there is none yet or `color_format` changed.
pub fn matchFormat(pass: *WorldPass, device: *const Device, cache: vk.PipelineCache, color_format: vk.Format, set_layout: vk.DescriptorSetLayout) Pipeline.Error!void {
    if (pass.pipeline) |pipeline| {
        if (pipeline.color_format == color_format) return;
    }
    const opaque_pipeline = try initPipeline(device, cache, color_format, set_layout, "fragmentMain", "world");
    errdefer {
        var failed = opaque_pipeline;
        failed.deinit(device);
    }
    const masked_pipeline = try initPipeline(device, cache, color_format, set_layout, "fragmentMasked", "world masked");
    pass.deinit(device);
    pass.pipeline = opaque_pipeline;
    pass.masked_pipeline = masked_pipeline;
}

fn initPipeline(device: *const Device, cache: vk.PipelineCache, color_format: vk.Format, set_layout: vk.DescriptorSetLayout, fragment_entry: [:0]const u8, name: []const u8) Pipeline.Error!Pipeline {
    return Pipeline.init(device, cache, .{
        .spirv = &shaders.world,
        .vertex_entry = "vertexMain",
        .fragment_entry = fragment_entry,
        .color_format = color_format,
        .depth_format = DepthBuffer.format,
        .depth_test = true,
        .dynamic_cull_mode = true,
        // A face whose (b - a) x (c - a) points at the camera winds clockwise on screen.
        .front_face = .clockwise,
        .push_constant_size = @sizeOf(DrawConstants),
        .push_constant_stages = push_constant_stages,
        .set_layouts = &.{set_layout},
        .name = name,
    });
}

/// Records `world`'s surfaces that `frustum` may see, with the scene at
/// `scene` (from `SceneConstants.write`), drawn into `viewport` and clipped to
/// `scissor`. A destroyed mesh draws nothing, a destroyed texture reads
/// as absent, and a destroyed lightmap draws with the fixed light (each logged once).
pub fn record(
    pass: *WorldPass,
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
    pass.recordSurfaces(vkd, command_buffer, pass.pipeline.?, false, mesh, textures, world.surfaces, scene, frustum);
    pass.recordSurfaces(vkd, command_buffer, pass.masked_pipeline.?, true, mesh, textures, world.surfaces, scene, frustum);
}

/// Records the `masked` ones of `surfaces` with `pipeline`.
fn recordSurfaces(
    pass: *WorldPass,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    pipeline: Pipeline,
    masked: bool,
    mesh: Meshes.Drawable,
    textures: *const Textures,
    surfaces: []const DrawList.World.Surface,
    scene: vk.DeviceAddress,
    frustum: Frustum,
) void {
    var bound = false;
    for (surfaces) |surface| {
        if ((surface.material.alpha_cutoff > 0) != masked) continue;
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
    std.debug.assert(@offsetOf(DrawConstants, "vertices") == 64 and @offsetOf(DrawConstants, "lightmap") == 80);
}
