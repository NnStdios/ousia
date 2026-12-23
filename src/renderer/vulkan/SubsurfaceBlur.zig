//! The two passes of `shaders/subsurface_blur.slang`: spreading the light that
//! entered surfaces across the screen into an image of its own, then down it,
//! adding what leaves them to the scene.

const std = @import("std");
const vk = @import("vulkan");
const shaders = @import("shaders");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const SubsurfaceTargets = @import("SubsurfaceTargets.zig");

/// Owns its pipelines; free with `deinit` once the GPU is done with them. Main thread only.
pub const SubsurfaceBlur = @This();

/// Must match `BlurConstants` in `shaders/subsurface_blur.slang`, which explains them.
pub const Constants = extern struct {
    light: u32,
    shape: u32,
    tint: u32,
    bins: u32,
    area: [4]i32,
    pixels_per_metre: f32,
    reach_max: f32,
};

/// For one kind of target.
pub const Pipelines = struct {
    /// Draws into `SubsurfaceTargets.Set.across`.
    across: Pipeline,
    /// Adds to the scene.
    down: Pipeline,
};

across: PipelineVariants = .{},
down: PipelineVariants = .{},

/// Frees the pipelines. The GPU must be done with them.
pub fn deinit(blur: *SubsurfaceBlur, builder: PipelineVariants.Builder) void {
    blur.across.free(builder);
    blur.down.free(builder);
}

/// The pipelines for scenes drawn into targets like `key`; null until they
/// are compiled in the background, which the first call starts.
pub fn pipelinesFor(blur: *SubsurfaceBlur, builder: PipelineVariants.Builder, key: PipelineVariants.Key) std.mem.Allocator.Error!?Pipelines {
    const across = try blur.across.getCompiled(builder, .{ .color_format = SubsurfaceTargets.across_format }, pipelineDesc("fragmentAcross"));
    const down = try blur.down.getCompiled(builder, .{ .color_format = key.color_format, .depth_format = key.depth_format, .blend = .additive }, pipelineDesc("fragmentDown"));
    return .{ .across = across orelse return null, .down = down orelse return null };
}

fn pipelineDesc(entry: [:0]const u8) Pipeline.Desc {
    return .{
        .spirv = &shaders.fullscreen,
        .fragment_spirv = &shaders.subsurface_blur,
        .vertex_entry = "vertexMain",
        .fragment_entry = entry,
        .cull_mode = .{},
        .push_constant_size = @sizeOf(Constants),
        .push_constant_stages = push_constant_stages,
        .name = "subsurface blur",
    };
}

/// Records `pipeline`, one of `Pipelines`, over the area of `constants`,
/// reading the bindless `set`.
pub fn record(pipeline: Pipeline, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, set: vk.DescriptorSet, constants: Constants, area: vk.Rect2D) void {
    vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline.layout, 0, &.{set}, null);
    vkd.cmdSetViewport(command_buffer, 0, &.{Pipeline.flippedViewport(area)});
    vkd.cmdSetScissor(command_buffer, 0, &.{area});
    vkd.cmdPushConstants(command_buffer, pipeline.layout, push_constant_stages, 0, @sizeOf(Constants), &constants);
    vkd.cmdDraw(command_buffer, 3, 1, 0, 0);
}

const push_constant_stages: vk.ShaderStageFlags = .{ .fragment = true };

comptime {
    std.debug.assert(@offsetOf(Constants, "area") == 16 and @offsetOf(Constants, "pixels_per_metre") == 32 and @sizeOf(Constants) == 40);
}
