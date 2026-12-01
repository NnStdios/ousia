//! Draws the 2D batches: the built-in quad pipeline, and one for each of the
//! game's own shaders, which share its vertex stage.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const zpool = @import("zpool");
const Context = @import("Context.zig");
const Device = @import("Device.zig");
const DepthBuffer = @import("DepthBuffer.zig");
const DynamicBuffer = @import("DynamicBuffer.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Pipeline = @import("Pipeline.zig");
const Textures = @import("Textures.zig");
const Batcher2d = @import("../Batcher2d.zig");
const Shader = @import("../Shader.zig");
const scaling = @import("../scaling.zig");

const log = core.log;
const Mat4 = core.math.Mat4;

/// Owns the pipelines, shader slots, and instance buffers; free with
/// `deinit` once the GPU is done with them. Main thread only.
pub const QuadPass = @This();

/// Shader creation failures; the reason is logged before returning.
pub const ShaderError = error{TooManyShaders} || Pipeline.Error;

/// The push constants; must match `QuadConstants` in `shaders/quad.slang`.
const QuadConstants = extern struct {
    /// Content pixels to clip space; uploaded as-is, see the shader's header.
    projection: Mat4,
};

/// What a shader's slot holds.
const Slot = struct {
    desc: Shader.Desc,
    /// Null until the first swapchain, whose format it needs.
    pipeline: ?Pipeline,
    /// Frames submitted when it was destroyed; set while it waits to be freed.
    destroyed_at: ?u64 = null,
};

/// Handles from this pool are exactly `Shader.Handle`.
const Slots = zpool.Pool(Shader.index_bits, Shader.generation_bits, Shader, Slot);

/// Null until the first swapchain, whose format it needs.
pipeline: ?Pipeline = null,
slots: Slots,
/// One per frame in flight, so the CPU never writes instances the GPU is still reading.
instances: [FrameSync.frames_in_flight]DynamicBuffer = @splat(.init(.{ .vertex_buffer = true })),
/// Set once a quad used a destroyed shader, so the warning is logged once.
warned_stale_shader: bool = false,

/// A pass with no pipelines yet; `gpa` owns the shader slots.
pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!QuadPass {
    return .{ .slots = Slots.initMaxCapacity(gpa) catch return error.OutOfMemory };
}

/// Frees every pipeline, the game's shaders, and the instance buffers. The
/// GPU must be done with them.
pub fn deinit(pass: *QuadPass, context: *const Context, allocator: *GpuAllocator) void {
    const device = &context.device;
    if (pass.pipeline) |*pipeline| pipeline.deinit(device);
    var live = pass.slots.liveHandles();
    while (live.next()) |handle| {
        var slot = pass.slots.getColumnsAssumeLive(handle);
        if (slot.pipeline) |*pipeline| pipeline.deinit(device);
    }
    pass.slots.deinit();
    for (&pass.instances) |*buffer| buffer.deinit(context, allocator);
}

/// (Re)builds the pipelines when there are none yet or `color_format`
/// changed. The GPU must be idle.
pub fn matchFormat(pass: *QuadPass, device: *const Device, cache: vk.PipelineCache, color_format: vk.Format, set_layout: vk.DescriptorSetLayout) Pipeline.Error!void {
    try rebuild(&pass.pipeline, device, cache, color_format, set_layout, null);
    var live = pass.slots.liveHandles();
    while (live.next()) |handle| {
        const slot = pass.slots.getColumnsAssumeLive(handle);
        try rebuild(pass.slots.getColumnPtrAssumeLive(handle, .pipeline), device, cache, color_format, set_layout, slot.desc);
    }
}

/// Makes `pipeline` one for `color_format`, drawing with `shader` or as a plain quad.
fn rebuild(pipeline: *?Pipeline, device: *const Device, cache: vk.PipelineCache, color_format: vk.Format, set_layout: vk.DescriptorSetLayout, shader: ?Shader.Desc) Pipeline.Error!void {
    if (pipeline.*) |old| {
        if (old.color_format == color_format) return;
    }
    const fresh = try Pipeline.init(device, cache, .{
        .spirv = &shaders.quad,
        .fragment_spirv = if (shader) |desc| desc.spirv else null,
        .vertex_entry = "vertexMain",
        .fragment_entry = "fragmentMain",
        .color_format = color_format,
        .depth_format = DepthBuffer.format,
        .vertex_attributes = &instance_attributes,
        .vertex_stride = @sizeOf(Batcher2d.Instance),
        .instanced = true,
        .push_constant_size = @sizeOf(QuadConstants),
        .set_layouts = &.{set_layout},
        .blend = .premultiplied,
        .name = if (shader) |desc| desc.name else "quad",
    });
    if (pipeline.*) |*old| old.deinit(device);
    pipeline.* = fresh;
}

/// Creates a shader; see `Renderer.createShader`.
pub fn createShader(pass: *QuadPass, device: *const Device, cache: vk.PipelineCache, set_layout: vk.DescriptorSetLayout, desc: Shader.Desc) ShaderError!Shader {
    var pipeline: ?Pipeline = null;
    // Without a swapchain yet, `matchFormat` builds it with the first one.
    if (pass.pipeline) |plain| try rebuild(&pipeline, device, cache, plain.color_format, set_layout, desc);
    errdefer if (pipeline) |*built| built.deinit(device);
    const handle = pass.slots.add(.{ .desc = desc, .pipeline = pipeline }) catch {
        log.err(.render, "cannot create shader {s}: all {d} shader slots are in use", .{ desc.name, Shader.max_count });
        return error.TooManyShaders;
    };
    return .{ .handle = handle };
}

/// Frees a shader; see `Renderer.destroyShader`.
pub fn destroyShader(pass: *QuadPass, shader: Shader, submitted: u64) void {
    const slot = pass.liveSlot(shader) orelse {
        log.warn(.render, "destroying shader {f}, which was already destroyed", .{shader.handle});
        return;
    };
    log.debug(.render, "destroying shader {s}", .{slot.desc.name});
    pass.slots.getColumnPtrAssumeLive(shader.handle, .destroyed_at).* = submitted;
}

/// Frees destroyed shaders no frame can still draw with. Call after waiting
/// for the fence of the frame about to record, `submitted` frames in.
pub fn collect(pass: *QuadPass, device: *const Device, submitted: u64) void {
    var live = pass.slots.liveHandles();
    while (live.next()) |handle| {
        var slot = pass.slots.getColumnsAssumeLive(handle);
        const destroyed_at = slot.destroyed_at orelse continue;
        if (!FrameSync.isRetired(destroyed_at, submitted)) continue;
        if (slot.pipeline) |*pipeline| pipeline.deinit(device);
        pass.slots.removeAssumeLive(handle);
    }
}

fn liveSlot(pass: *const QuadPass, shader: Shader) ?Slot {
    const slot = pass.slots.getColumnsIfLive(shader.handle) orelse return null;
    return if (slot.destroyed_at == null) slot else null;
}

/// Copies `batcher`'s instances into frame `frame_index`'s buffer, which the
/// GPU must be done with, and returns it.
pub fn prepare(pass: *QuadPass, context: *const Context, allocator: *GpuAllocator, frame_index: usize, batcher: *const Batcher2d) DynamicBuffer.Error!vk.Buffer {
    const bytes = std.mem.sliceAsBytes(batcher.instances.items);
    const buffer = &pass.instances[frame_index];
    const mapped = try buffer.reserve(context, allocator, bytes.len);
    @memcpy(mapped[0..bytes.len], bytes);
    return buffer.handle;
}

/// Records `batches`, whose instances are in `instances` (from `prepare`),
/// with `placed.src` (content pixels) spread over `placed.dst` (pixels of
/// the image being drawn). A destroyed shader draws plain quads (logged once).
pub fn record(
    pass: *QuadPass,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    textures: *const Textures,
    batches: []const Batcher2d.Batch,
    instances: vk.Buffer,
    placed: scaling.Placement,
) void {
    const plain = pass.pipeline.?;
    // Every pipeline has the same layout, so what is bound stays bound across them.
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, plain.layout, 0, &.{textures.set}, null);
    vkd.cmdSetViewport(command_buffer, 0, &.{Pipeline.flippedViewport(rect2d(placed.dst))});
    vkd.cmdBindVertexBuffers(command_buffer, 0, &.{instances}, &.{0});
    const src = placed.src;
    const left: f32 = @floatFromInt(src.x);
    const top: f32 = @floatFromInt(src.y);
    const right = left + @as(f32, @floatFromInt(src.width));
    const bottom = top + @as(f32, @floatFromInt(src.height));
    const constants: QuadConstants = .{ .projection = .orthographic(left, right, top, bottom, 0, 1) };
    vkd.cmdPushConstants(command_buffer, plain.layout, .{ .vertex = true }, 0, @sizeOf(QuadConstants), &constants);
    var bound: vk.Pipeline = .null;
    for (batches) |batch| {
        const pipeline = pass.pipelineFor(batch.shader);
        if (pipeline != bound) vkd.cmdBindPipeline(command_buffer, .graphics, pipeline);
        bound = pipeline;
        vkd.cmdSetScissor(command_buffer, 0, &.{rect2d(placed.scissor(batch.clip))});
        vkd.cmdDraw(command_buffer, Batcher2d.vertices_per_quad, batch.instance_count, 0, batch.first_instance);
    }
}

fn pipelineFor(pass: *QuadPass, shader: ?Shader) vk.Pipeline {
    const wanted = shader orelse return pass.pipeline.?.handle;
    if (pass.liveSlot(wanted)) |slot| return slot.pipeline.?.handle;
    if (!pass.warned_stale_shader) {
        log.warn(.render, "a quad used destroyed shader {f}; drawing it without (logged once)", .{wanted.handle});
        pass.warned_stale_shader = true;
    }
    return pass.pipeline.?.handle;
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
