//! Draws a draw list's sprites over the solid scene: depth-tested but not
//! written, so they hide behind geometry and not behind each other. They
//! go into a per-frame buffer in draw order, alpha sprites far to near,
//! then additive ones, and the vertex shader pulls each by instance index.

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
const Pipeline = @import("Pipeline.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Texture = @import("../Texture.zig");

const log = core.log;
const Mat4 = core.math.Mat4;
const Sprite = DrawList.Sprite;

/// Owns the pipelines, sprite buffers, and sort storage; free with
/// `deinit` once the GPU is done with them. Main thread only.
pub const SpritePass = @This();

/// Must match `Sprite` in `shaders/sprite.slang`.
const GpuSprite = extern struct {
    position: [3]f32,
    rotation: f32,
    size: [2]f32,
    texture: u32,
    padding: u32 = 0,
    color: DrawList.Color,
    uv: [4]f32,
};

/// Must match `DrawConstants` in `shaders/sprite.slang`.
const DrawConstants = extern struct {
    sprites: vk.DeviceAddress,
    scene: vk.DeviceAddress,
};

/// Where `prepare` put one frame's sprites: `alpha_count` alpha sprites,
/// then `additive_count` additive ones.
pub const Prepared = struct {
    sprites: vk.DeviceAddress,
    alpha_count: u32,
    additive_count: u32,
};

/// One sprite's place in the draw order.
const Ordered = struct {
    index: u32,
    blend: Sprite.Blend,
    /// Distance along the view direction, m.
    depth: f32,

    fn drawnBefore(_: void, a: Ordered, b: Ordered) bool {
        if (a.blend != b.blend) return a.blend == .alpha;
        return a.depth > b.depth;
    }
};

/// Built with the first swapchain, since they need the swapchain's format.
alpha_pipeline: ?Pipeline = null,
additive_pipeline: ?Pipeline = null,
/// One per frame in flight, so the CPU never writes sprites the GPU is still reading.
sprites: [FrameSync.frames_in_flight]DynamicBuffer = @splat(.init(.{ .storage_buffer = true, .shader_device_address = true })),
/// Kept between frames, so steady frames allocate nothing.
order: std.ArrayList(Ordered) = .empty,
/// Set once a sprite used a destroyed texture, so the warning is logged once.
warned_stale_texture: bool = false,

/// Frees the pipelines, buffers, and sort storage. The GPU must be done with them.
pub fn deinit(pass: *SpritePass, gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator) void {
    if (pass.alpha_pipeline) |*pipeline| pipeline.deinit(&context.device);
    if (pass.additive_pipeline) |*pipeline| pipeline.deinit(&context.device);
    for (&pass.sprites) |*buffer| buffer.deinit(context, allocator);
    pass.order.deinit(gpa);
}

/// (Re)builds the pipelines when there are none yet or `color_format` changed.
pub fn matchFormat(pass: *SpritePass, device: *const Device, cache: vk.PipelineCache, color_format: vk.Format, set_layout: vk.DescriptorSetLayout) Pipeline.Error!void {
    if (pass.alpha_pipeline) |pipeline| {
        if (pipeline.color_format == color_format) return;
    }
    var alpha = try buildPipeline(device, cache, color_format, set_layout, .alpha, "sprite alpha");
    errdefer alpha.deinit(device);
    const additive = try buildPipeline(device, cache, color_format, set_layout, .additive, "sprite additive");
    if (pass.alpha_pipeline) |*old| old.deinit(device);
    if (pass.additive_pipeline) |*old| old.deinit(device);
    pass.alpha_pipeline = alpha;
    pass.additive_pipeline = additive;
}

fn buildPipeline(device: *const Device, cache: vk.PipelineCache, color_format: vk.Format, set_layout: vk.DescriptorSetLayout, blend: Pipeline.Blend, name: []const u8) Pipeline.Error!Pipeline {
    return Pipeline.init(device, cache, .{
        .spirv = &shaders.sprite,
        .vertex_entry = "vertexMain",
        .fragment_entry = "fragmentMain",
        .color_format = color_format,
        .depth_format = DepthBuffer.format,
        .depth_test = true,
        .depth_write = false,
        .push_constant_size = @sizeOf(DrawConstants),
        .set_layouts = &.{set_layout},
        .blend = blend,
        .name = name,
    });
}

/// Writes `sprites`, in draw order as seen through `view`, into frame
/// `frame_index`'s buffer, which the GPU must be done with. A destroyed
/// texture draws white (logged once).
pub fn prepare(
    pass: *SpritePass,
    gpa: std.mem.Allocator,
    context: *const Context,
    allocator: *GpuAllocator,
    frame_index: usize,
    textures: *const Textures,
    sprites: []const Sprite,
    view: Mat4,
) (DynamicBuffer.Error || std.mem.Allocator.Error)!Prepared {
    try pass.order.resize(gpa, sprites.len);
    const alpha_count = sortForDrawing(pass.order.items, sprites, view);

    const size = sprites.len * @sizeOf(GpuSprite);
    const buffer = &pass.sprites[frame_index];
    const mapped = try buffer.reserve(context, allocator, size);
    const written = std.mem.bytesAsSlice(GpuSprite, mapped[0..size]);
    for (written, pass.order.items) |*out, ordered| {
        const sprite = sprites[ordered.index];
        out.* = .{
            .position = .{ sprite.position.x, sprite.position.y, sprite.position.z },
            .rotation = sprite.rotation,
            .size = sprite.size,
            .texture = pass.textureSlot(textures, sprite.texture),
            .color = sprite.color,
            .uv = .{ sprite.uv.x, sprite.uv.y, sprite.uv.width, sprite.uv.height },
        };
    }
    return .{
        .sprites = context.device.api().getBufferDeviceAddress(&.{ .buffer = buffer.handle }),
        .alpha_count = alpha_count,
        .additive_count = @intCast(sprites.len - alpha_count),
    };
}

fn textureSlot(pass: *SpritePass, textures: *const Textures, texture: ?Texture) u32 {
    return textures.descriptorIndex(texture) orelse {
        if (!pass.warned_stale_texture) {
            log.warn(.render, "a sprite used a destroyed texture; drawing it white (logged once)", .{});
            pass.warned_stale_texture = true;
        }
        return textures.descriptorIndex(null).?;
    };
}

/// Fills `order`, as long as `sprites`, with the draw order and returns
/// how many alpha sprites lead it.
fn sortForDrawing(order: []Ordered, sprites: []const Sprite, view: Mat4) u32 {
    var alpha_count: u32 = 0;
    for (order, sprites, 0..) |*out, sprite, i| {
        out.* = .{ .index = @intCast(i), .blend = sprite.blend, .depth = view.transformPoint(sprite.position).z };
        if (sprite.blend == .alpha) alpha_count += 1;
    }
    std.mem.sortUnstable(Ordered, order, {}, Ordered.drawnBefore);
    return alpha_count;
}

/// Records the sprites at `prepared` (from `prepare`) with the scene at
/// `scene`, drawn into `viewport` and clipped to `scissor`.
pub fn record(
    pass: *SpritePass,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    textures: *const Textures,
    prepared: Prepared,
    scene: vk.DeviceAddress,
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
) void {
    const constants: DrawConstants = .{ .sprites = prepared.sprites, .scene = scene };
    const runs = [_]struct { pipeline: Pipeline, count: u32, first: u32 }{
        .{ .pipeline = pass.alpha_pipeline.?, .count = prepared.alpha_count, .first = 0 },
        .{ .pipeline = pass.additive_pipeline.?, .count = prepared.additive_count, .first = prepared.alpha_count },
    };
    for (runs) |run| {
        if (run.count == 0) continue;
        vkd.cmdBindPipeline(command_buffer, .graphics, run.pipeline.handle);
        vkd.cmdBindDescriptorSets(command_buffer, .graphics, run.pipeline.layout, 0, &.{textures.set}, null);
        vkd.cmdSetViewport(command_buffer, 0, &.{viewport});
        vkd.cmdSetScissor(command_buffer, 0, &.{scissor});
        vkd.cmdPushConstants(command_buffer, run.pipeline.layout, .{ .vertex = true }, 0, @sizeOf(DrawConstants), &constants);
        vkd.cmdDraw(command_buffer, quad_vertices, run.count, 0, run.first);
    }
}

/// Vertices of the two triangles in `shaders/sprite.slang`.
const quad_vertices = 6;

comptime {
    std.debug.assert(@offsetOf(GpuSprite, "color") == 32 and @offsetOf(GpuSprite, "uv") == 48 and @sizeOf(GpuSprite) == 64);
}

test "alpha sprites come first, far to near, and additive ones after them" {
    const at = struct {
        fn z(depth: f32, blend: Sprite.Blend) Sprite {
            return .{ .position = .{ .x = 0, .y = 0, .z = depth }, .size = .{ 1, 1 }, .blend = blend };
        }
    };
    const sprites = [_]Sprite{ at.z(1, .additive), at.z(2, .alpha), at.z(9, .additive), at.z(7, .alpha), at.z(4, .alpha) };
    const view: Mat4 = .lookTo(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 });
    var order: [sprites.len]Ordered = undefined;

    const alpha_count = sortForDrawing(&order, &sprites, view);

    try std.testing.expectEqual(3, alpha_count);
    try std.testing.expectEqualSlices(u32, &.{ 3, 4, 1 }, &.{ order[0].index, order[1].index, order[2].index });
    try std.testing.expect(order[3].blend == .additive and order[4].blend == .additive);
}

test "depth is measured along the view, not from the origin" {
    const view: Mat4 = .lookTo(.{ .x = 0, .y = 0, .z = 10 }, .{ .x = 0, .y = 0, .z = -1 }, .{ .x = 0, .y = 1, .z = 0 });
    const sprites = [_]Sprite{
        .{ .position = .{ .x = 0, .y = 0, .z = 8 }, .size = .{ 1, 1 } },
        .{ .position = .{ .x = 0, .y = 0, .z = 2 }, .size = .{ 1, 1 } },
    };
    var order: [sprites.len]Ordered = undefined;
    _ = sortForDrawing(&order, &sprites, view);
    try std.testing.expectEqual(1, order[0].index);
}
