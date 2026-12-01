//! Draws a triangle covering a target, or the part of it a pass asks for,
//! with a game's shader. The shader's parameters are in the frame's memory,
//! and the targets it reads are bindless like any texture.

const std = @import("std");
const vk = @import("vulkan");
const shaders = @import("shaders");
const Frame = @import("../Frame.zig");
const Shader = @import("../Shader.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");

/// Must match `FullscreenConstants` in `shaders/ousia_fullscreen.slang`.
pub const Constants = extern struct {
    /// Descriptor slots.
    reads: [Frame.reads_max]u32 = @splat(0),
    /// Of the camera whose depth each read holds, m.
    nears: [Frame.reads_max]f32 = @splat(0),
    params: vk.DeviceAddress,
    /// One pixel of the target, in `uv`.
    pixel: [2]f32,
};

/// What a shader of kind `fullscreen` is built into.
pub fn pipelineDesc(shader: Shader.Desc) Pipeline.Desc {
    return .{
        .spirv = &shaders.fullscreen,
        .fragment_spirv = shader.spirv,
        .vertex_entry = "vertexMain",
        .fragment_entry = "fragmentMain",
        .cull_mode = .{},
        .push_constant_size = @sizeOf(Constants),
        .push_constant_stages = .{ .fragment = true },
        .name = shader.name,
    };
}

/// What to look its pipeline up by.
pub fn pipelineKey(color_format: vk.Format, blend: Frame.Blend) PipelineVariants.Key {
    return .{ .color_format = color_format, .blend = switch (blend) {
        .replace => .none,
        .over => .premultiplied,
        .add => .additive,
    } };
}

/// Records `pipeline` over `area`, pixels of the image being drawn.
pub fn record(pipeline: Pipeline, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, set: vk.DescriptorSet, constants: Constants, area: vk.Rect2D) void {
    vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline.layout, 0, &.{set}, null);
    vkd.cmdSetViewport(command_buffer, 0, &.{.{
        .x = @floatFromInt(area.offset.x),
        .y = @floatFromInt(area.offset.y),
        .width = @floatFromInt(area.extent.width),
        .height = @floatFromInt(area.extent.height),
        .min_depth = 0,
        .max_depth = 1,
    }});
    vkd.cmdSetScissor(command_buffer, 0, &.{area});
    vkd.cmdPushConstants(command_buffer, pipeline.layout, .{ .fragment = true }, 0, @sizeOf(Constants), &constants);
    vkd.cmdDraw(command_buffer, vertices, 1, 0, 0);
}

const vertices = 3;

comptime {
    std.debug.assert(@offsetOf(Constants, "nears") == 32 and @offsetOf(Constants, "params") == 64 and @sizeOf(Constants) == 80);
}
