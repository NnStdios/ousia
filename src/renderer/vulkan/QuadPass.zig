//! Draws the 2D batches: the built-in quad pipelines, and those of games'
//! own shaders (`Shaders`), which share their vertex stage.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const FrameArena = @import("FrameArena.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const Shaders = @import("Shaders.zig");
const Textures = @import("Textures.zig");
const Batcher2d = @import("../Batcher2d.zig");
const Shader = @import("../Shader.zig");
const scaling = @import("../scaling.zig");

const Mat4 = core.math.Mat4;

/// Owns the built-in pipelines; free with `deinit` once the GPU is done with
/// them. Main thread only.
pub const QuadPass = @This();

/// The push constants; must match `QuadConstants` in `shaders/quad.slang`.
const QuadConstants = extern struct {
    /// Content pixels to clip space; uploaded as-is, see the shader's header.
    projection: Mat4,
};

pipelines: PipelineVariants = .{},

/// Frees the pipelines. The GPU must be done with them.
pub fn deinit(pass: *QuadPass, builder: PipelineVariants.Builder) void {
    pass.pipelines.free(builder);
}

/// What quads are drawn with, with `shader`'s fragment stage or the built-in one.
pub fn pipelineDesc(shader: ?Shader.Desc) Pipeline.Desc {
    return .{
        .spirv = &shaders.quad,
        .fragment_spirv = if (shader) |desc| desc.spirv else null,
        .vertex_entry = "vertexMain",
        .fragment_entry = "fragmentMain",
        .vertex_attributes = &instance_attributes,
        .vertex_stride = @sizeOf(Batcher2d.Instance),
        .instanced = true,
        .push_constant_size = @sizeOf(QuadConstants),
        .name = if (shader) |desc| desc.name else "quad",
    };
}

/// Adds the built-in pipeline for targets like `key`, and every quad shader's, to `warm_up`.
pub fn warmUp(pass: *const QuadPass, builder: PipelineVariants.Builder, all: *Shaders, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    try pass.pipelines.warmUp(builder, key, pipelineDesc(null), warm_up);
    try all.warmUpQuads(builder, key, warm_up);
}

/// What quads are drawn into, as `color_format` and `depth_format` say.
pub fn pipelineKey(color_format: vk.Format, depth_format: vk.Format) PipelineVariants.Key {
    return .{ .color_format = color_format, .depth_format = depth_format, .blend = .premultiplied };
}

/// Records `batches`, whose instances are `instances`, into targets like
/// `key`, with `placed.src` (content pixels) spread over `placed.dst` (pixels
/// of the image being drawn). A destroyed shader draws plain quads (logged once).
pub fn record(
    pass: *QuadPass,
    builder: PipelineVariants.Builder,
    all: *Shaders,
    key: PipelineVariants.Key,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    textures: *const Textures,
    batches: []const Batcher2d.Batch,
    instances: FrameArena.Piece,
    placed: scaling.Placement,
) PipelineVariants.Error!void {
    // So the first frame, cleared to show the window, does not wait for the pipeline.
    if (batches.len == 0) return;
    const plain = try pass.pipelines.get(builder, key, pipelineDesc(null));
    // Every pipeline has the same layout, so what is bound stays bound across them.
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, plain.layout, 0, &.{textures.set}, null);
    vkd.cmdSetViewport(command_buffer, 0, &.{Pipeline.flippedViewport(rect2d(placed.dst))});
    vkd.cmdBindVertexBuffers(command_buffer, 0, &.{instances.buffer}, &.{instances.offset});
    const src = placed.src;
    const left: f32 = @floatFromInt(src.x);
    const top: f32 = @floatFromInt(src.y);
    const right = left + @as(f32, @floatFromInt(src.width));
    const bottom = top + @as(f32, @floatFromInt(src.height));
    const constants: QuadConstants = .{ .projection = .orthographic(left, right, top, bottom, 0, 1) };
    vkd.cmdPushConstants(command_buffer, plain.layout, .{ .vertex = true }, 0, @sizeOf(QuadConstants), &constants);
    var bound: vk.Pipeline = .null;
    for (batches) |batch| {
        const own = if (batch.shader) |shader| try all.pipeline(builder, shader, .quad, key) else null;
        const wanted = (own orelse plain).handle;
        if (wanted != bound) vkd.cmdBindPipeline(command_buffer, .graphics, wanted);
        bound = wanted;
        vkd.cmdSetScissor(command_buffer, 0, &.{rect2d(placed.scissor(batch.clip))});
        vkd.cmdDraw(command_buffer, Batcher2d.vertices_per_quad, batch.instance_count, 0, batch.first_instance);
    }
}

fn rect2d(rect: scaling.Rect) vk.Rect2D {
    return .{
        .offset = .{ .x = @intCast(rect.x), .y = @intCast(rect.y) },
        .extent = .{ .width = rect.width, .height = rect.height },
    };
}

/// `Batcher2d.Instance` as the quad shader reads it, its fields in location order.
const instance_attributes = [_]vk.VertexInputAttributeDescription{
    attribute(0, "position", .r32g32_sfloat),
    attribute(1, "size", .r32g32_sfloat),
    attribute(2, "uv_position", .r32g32_sfloat),
    attribute(3, "uv_size", .r32g32_sfloat),
    attribute(4, "color", .r32g32b32a32_sfloat),
    attribute(5, "texture", .r32_uint),
    attribute(6, "corner_power", .r32_sfloat),
    attribute(7, "corner_radius", .r32g32b32a32_sfloat),
    attribute(8, "border", .r32g32b32a32_sfloat),
    attribute(9, "rotation", .r32_sfloat),
    attribute(10, "flags", .r32_uint),
    attribute(11, "params", .r32g32b32a32_sfloat),
};

fn attribute(location: u32, comptime field: []const u8, format: vk.Format) vk.VertexInputAttributeDescription {
    return .{ .location = location, .binding = 0, .format = format, .offset = @offsetOf(Batcher2d.Instance, field) };
}
