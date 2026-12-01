//! Draws a draw list's 3D scene: every mesh, lit and depth-tested with
//! reverse depth. Each draw's transform and light go into a per-frame
//! buffer, read like the scene constants (`SceneConstants`) and each
//! mesh's vertices through device addresses, so a draw binds only its
//! index buffer and push constants.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const Context = @import("Context.zig");
const Device = @import("Device.zig");
const DepthBuffer = @import("DepthBuffer.zig");
const DynamicBuffer = @import("DynamicBuffer.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const MeshParts = @import("MeshParts.zig");
const Meshes = @import("Meshes.zig");
const Pipeline = @import("Pipeline.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");

const log = core.log;
const Mat4 = core.math.Mat4;

/// Owns the pipeline and draw buffers; free with `deinit` once the GPU is
/// done with them. Main thread only.
pub const MeshPass = @This();

/// Must match `DrawData` in `shaders/scene.slang`.
pub const DrawData = extern struct {
    model: Mat4,
    /// `DrawList.AmbientCube`, each face padded to four floats.
    ambient: [6][4]f32,
    /// 0 lights the mesh with the fixed sun and sky instead of `ambient`.
    has_ambient: u32,
    padding: [3]u32 = @splat(0),
};

/// Must match `DrawConstants` in `shaders/mesh.slang`.
const DrawConstants = extern struct {
    material: MaterialConstants,
    draw: vk.DeviceAddress,
    vertices: vk.DeviceAddress,
    scene: vk.DeviceAddress,
};

/// Built with the first swapchain, since it needs the swapchain's format.
pipeline: ?Pipeline = null,
/// One per frame in flight, so the CPU never writes draws the GPU is still reading.
draws: [FrameSync.frames_in_flight]DynamicBuffer = @splat(.init(.{ .storage_buffer = true, .shader_device_address = true })),
/// Set once a draw list used a destroyed mesh, so the warning is logged once.
warned_stale_mesh: bool = false,
parts: MeshParts = .{},

/// Frees the pipeline and draw buffers. The GPU must be done with them.
pub fn deinit(pass: *MeshPass, context: *const Context, allocator: *GpuAllocator) void {
    if (pass.pipeline) |*pipeline| pipeline.deinit(&context.device);
    for (&pass.draws) |*buffer| buffer.deinit(context, allocator);
}

/// (Re)builds the pipeline when there is none yet or `color_format` changed.
pub fn matchFormat(pass: *MeshPass, device: *const Device, cache: vk.PipelineCache, color_format: vk.Format, set_layout: vk.DescriptorSetLayout) Pipeline.Error!void {
    if (pass.pipeline) |pipeline| {
        if (pipeline.color_format == color_format) return;
    }
    const fresh = try Pipeline.init(device, cache, .{
        .spirv = &shaders.mesh,
        .vertex_entry = "vertexMain",
        .fragment_entry = "fragmentMain",
        .color_format = color_format,
        .depth_format = DepthBuffer.format,
        .depth_test = true,
        // A face whose (b - a) x (c - a) points at the camera winds clockwise on screen.
        .front_face = .clockwise,
        .dynamic_cull_mode = true,
        .push_constant_size = @sizeOf(DrawConstants),
        .push_constant_stages = push_constant_stages,
        .set_layouts = &.{set_layout},
        .name = "mesh",
    });
    if (pass.pipeline) |*old| old.deinit(device);
    pass.pipeline = fresh;
}

/// Writes the transform and light of every mesh in `list`, in order, into
/// frame `frame_index`'s buffer, which the GPU must be done with, and
/// returns its device address for `record`.
pub fn prepare(pass: *MeshPass, context: *const Context, allocator: *GpuAllocator, frame_index: usize, list: *const DrawList) DynamicBuffer.Error!vk.DeviceAddress {
    const buffer = &pass.draws[frame_index];
    const mapped = try buffer.reserve(context, allocator, list.meshes.items.len * @sizeOf(DrawData));
    const draws = std.mem.bytesAsSlice(DrawData, mapped[0 .. list.meshes.items.len * @sizeOf(DrawData)]);
    for (draws, list.meshes.items) |*out, draw| out.* = drawData(draw);
    return context.device.api().getBufferDeviceAddress(&.{ .buffer = buffer.handle });
}

/// `draw`'s transform and light as the shaders read them.
pub fn drawData(draw: DrawList.MeshDraw) DrawData {
    var data: DrawData = .{ .model = draw.transform, .ambient = @splat(@splat(0)), .has_ambient = 0 };
    if (draw.ambient) |cube| {
        for (&data.ambient, cube) |*out, face| out.* = .{ face[0], face[1], face[2], 0 };
        data.has_ambient = 1;
    }
    return data;
}

/// Records every mesh in `list`, part by part, with its draw data at
/// `draws` (from `prepare`) and the scene at `scene` (from `SceneConstants.write`),
/// drawn into `viewport`, each in its layer's share of the depth range,
/// and clipped to `scissor`. Destroyed meshes are skipped (logged once).
pub fn record(
    pass: *MeshPass,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    list: *const DrawList,
    draws: vk.DeviceAddress,
    scene: vk.DeviceAddress,
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
) void {
    const pipeline = pass.pipeline.?;
    vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline.layout, 0, &.{textures.set}, null);
    vkd.cmdSetScissor(command_buffer, 0, &.{scissor});
    var layer: ?DrawList.Layer = null;
    for (list.meshes.items, 0..) |draw, i| {
        const mesh = meshes.get(draw.mesh) orelse {
            if (!pass.warned_stale_mesh) {
                log.warn(.render, "a draw list used destroyed mesh {f}; skipping it (logged once)", .{draw.mesh.handle});
                pass.warned_stale_mesh = true;
            }
            continue;
        };
        if (layer != draw.layer) {
            layer = draw.layer;
            vkd.cmdSetViewport(command_buffer, 0, &.{DepthBuffer.layerViewport(viewport, draw.layer)});
        }
        var constants: DrawConstants = .{ .material = undefined, .draw = draws + i * @sizeOf(DrawData), .vertices = mesh.vertices, .scene = scene };
        vkd.cmdBindIndexBuffer(command_buffer, mesh.buffer, mesh.index_offset, .uint32);
        pass.parts.draw(vkd, command_buffer, pipeline.layout, push_constant_stages, textures, mesh.index_count, draw.parts, &constants);
    }
}

/// The fragment stage reads the material, the draw's light, and the scene's dynamic lights.
const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

comptime {
    std.debug.assert(@offsetOf(DrawConstants, "draw") == 64);
    std.debug.assert(@offsetOf(DrawData, "ambient") == 64 and @offsetOf(DrawData, "has_ambient") == 160 and @sizeOf(DrawData) == 176);
}
