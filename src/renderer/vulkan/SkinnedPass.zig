//! Draws a draw list's skinned meshes, lit and depth-tested like
//! `MeshPass`. Each draw's data and the frame's joint matrices go into
//! per-frame buffers the vertex shader reads through device addresses.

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
const Meshes = @import("Meshes.zig");
const MeshParts = @import("MeshParts.zig");
const MeshPass = @import("MeshPass.zig");
const Pipeline = @import("Pipeline.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");

const log = core.log;
const Mat4 = core.math.Mat4;
const DrawData = MeshPass.DrawData;

/// Owns the pipeline and draw buffers; free with `deinit` once the GPU is
/// done with them. Main thread only.
pub const SkinnedPass = @This();

/// Must match `DrawConstants` in `shaders/skinned.slang`.
const DrawConstants = extern struct {
    material: MaterialConstants,
    draw: vk.DeviceAddress,
    vertices: vk.DeviceAddress,
    skin: vk.DeviceAddress,
    joints: vk.DeviceAddress,
    scene: vk.DeviceAddress,
};

/// Where `prepare` put one frame's data.
pub const Prepared = struct {
    draws: vk.DeviceAddress,
    joints: vk.DeviceAddress,
};

const buffer_usage: vk.BufferUsageFlags = .{ .storage_buffer = true, .shader_device_address = true };

/// Built with the first swapchain, since it needs the swapchain's format.
pipeline: ?Pipeline = null,
/// One per frame in flight, so the CPU never writes data the GPU is still reading.
draws: [FrameSync.frames_in_flight]DynamicBuffer = @splat(.init(buffer_usage)),
joints: [FrameSync.frames_in_flight]DynamicBuffer = @splat(.init(buffer_usage)),
/// Set once a draw list used a destroyed or unskinned mesh, so the warning is logged once.
warned_bad_mesh: bool = false,
parts: MeshParts = .{},

/// Frees the pipeline and draw buffers. The GPU must be done with them.
pub fn deinit(pass: *SkinnedPass, context: *const Context, allocator: *GpuAllocator) void {
    if (pass.pipeline) |*pipeline| pipeline.deinit(&context.device);
    for (&pass.draws) |*buffer| buffer.deinit(context, allocator);
    for (&pass.joints) |*buffer| buffer.deinit(context, allocator);
}

/// (Re)builds the pipeline when there is none yet or `color_format` changed.
pub fn matchFormat(pass: *SkinnedPass, device: *const Device, cache: vk.PipelineCache, color_format: vk.Format, set_layout: vk.DescriptorSetLayout) Pipeline.Error!void {
    if (pass.pipeline) |pipeline| {
        if (pipeline.color_format == color_format) return;
    }
    const fresh = try Pipeline.init(device, cache, .{
        .spirv = &shaders.skinned,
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
        .name = "skinned",
    });
    if (pass.pipeline) |*old| old.deinit(device);
    pass.pipeline = fresh;
}

/// Writes every skinned draw and joint matrix in `list` into frame
/// `frame_index`'s buffers, which the GPU must be done with.
pub fn prepare(pass: *SkinnedPass, context: *const Context, allocator: *GpuAllocator, frame_index: usize, list: *const DrawList) DynamicBuffer.Error!Prepared {
    const draw_size = list.skinned.items.len * @sizeOf(DrawData);
    const draw_buffer = &pass.draws[frame_index];
    const mapped_draws = try draw_buffer.reserve(context, allocator, draw_size);
    const draws = std.mem.bytesAsSlice(DrawData, mapped_draws[0..draw_size]);
    for (draws, list.skinned.items) |*out, skinned| out.* = MeshPass.drawData(skinned.draw);

    const joint_bytes = std.mem.sliceAsBytes(list.joints.items);
    const joint_buffer = &pass.joints[frame_index];
    const mapped_joints = try joint_buffer.reserve(context, allocator, joint_bytes.len);
    @memcpy(mapped_joints[0..joint_bytes.len], joint_bytes);

    const vkd = context.device.api();
    return .{
        .draws = vkd.getBufferDeviceAddress(&.{ .buffer = draw_buffer.handle }),
        .joints = vkd.getBufferDeviceAddress(&.{ .buffer = joint_buffer.handle }),
    };
}

/// Records every skinned mesh in `list` with the data at `prepared` and the
/// scene at `scene`, drawn into `viewport`, each in its layer's share of
/// the depth range, and clipped to `scissor`.
/// Destroyed and unskinned meshes are skipped (logged once).
pub fn record(
    pass: *SkinnedPass,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    list: *const DrawList,
    prepared: Prepared,
    scene: vk.DeviceAddress,
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
) void {
    if (list.skinned.items.len == 0) return;
    const pipeline = pass.pipeline.?;
    vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline.layout, 0, &.{textures.set}, null);
    vkd.cmdSetScissor(command_buffer, 0, &.{scissor});
    var layer: ?DrawList.Layer = null;
    for (list.skinned.items, 0..) |skinned, i| {
        const mesh = pass.drawable(meshes, skinned) orelse continue;
        if (layer != skinned.draw.layer) {
            layer = skinned.draw.layer;
            vkd.cmdSetViewport(command_buffer, 0, &.{DepthBuffer.layerViewport(viewport, skinned.draw.layer)});
        }
        var constants: DrawConstants = .{
            .material = undefined,
            .draw = prepared.draws + i * @sizeOf(DrawData),
            .vertices = mesh.vertices,
            .skin = mesh.skin,
            .joints = prepared.joints + @as(u64, skinned.first_joint) * @sizeOf(Mat4),
            .scene = scene,
        };
        vkd.cmdBindIndexBuffer(command_buffer, mesh.buffer, mesh.index_offset, .uint32);
        pass.parts.draw(vkd, command_buffer, pipeline.layout, push_constant_stages, textures, mesh.index_count, skinned.draw.parts, &constants);
    }
}

fn drawable(pass: *SkinnedPass, meshes: *const Meshes, skinned: DrawList.SkinnedDraw) ?Meshes.Drawable {
    if (meshes.get(skinned.draw.mesh)) |mesh| {
        if (mesh.skin != 0) return mesh;
    }
    if (!pass.warned_bad_mesh) {
        log.warn(.render, "a draw list used destroyed or unskinned mesh {f}; skipping it (logged once)", .{skinned.draw.mesh.handle});
        pass.warned_bad_mesh = true;
    }
    return null;
}

/// The fragment stage reads the material, the draw's light, and the scene's dynamic lights.
const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };
