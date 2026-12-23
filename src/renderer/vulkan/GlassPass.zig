//! Gets each piece of glass ready to draw: pauses the scene's drawing to
//! copy what is behind the glass, with smaller and blurrier levels, and to
//! draw the glass's back faces, then goes on. Only what was drawn since the
//! last copy is copied again, so glass behind glass, smoke, and sprites is
//! seen through as it is.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const barrier = @import("barrier.zig");
const depth = @import("depth.zig");
const Context = @import("Context.zig");
const GlassChain = @import("GlassChain.zig");
const GlassTargets = @import("GlassTargets.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const MaterialSections = @import("MaterialSections.zig");
const Targets = @import("Targets.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;
const State = Targets.State;

/// Owns the glass images; free with `deinit` once the GPU is done with them. Main thread only.
pub const GlassPass = @This();

/// Pixels of a target, from `x0, y0` up to but not including `x1, y1`.
pub const Rect = struct {
    x0: i32 = 0,
    y0: i32 = 0,
    x1: i32 = 0,
    y1: i32 = 0,

    pub const empty: Rect = .{};

    pub fn isEmpty(rect: Rect) bool {
        return rect.x1 <= rect.x0 or rect.y1 <= rect.y0;
    }

    /// The smallest rectangle holding both.
    pub fn merged(a: Rect, b: Rect) Rect {
        if (a.isEmpty()) return b;
        if (b.isEmpty()) return a;
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }

    /// All of `extent`.
    pub fn whole(extent: vk.Extent2D) Rect {
        return .{ .x1 = @intCast(extent.width), .y1 = @intCast(extent.height) };
    }

    fn clamped(rect: Rect, extent: vk.Extent2D) Rect {
        return .{
            .x0 = std.math.clamp(rect.x0, 0, @as(i32, @intCast(extent.width))),
            .y0 = std.math.clamp(rect.y0, 0, @as(i32, @intCast(extent.height))),
            .x1 = std.math.clamp(rect.x1, 0, @as(i32, @intCast(extent.width))),
            .y1 = std.math.clamp(rect.y1, 0, @as(i32, @intCast(extent.height))),
        };
    }
};

/// One of the images the scene is drawn into.
pub const Attachment = struct {
    image: vk.Image,
    view: vk.ImageView,
    format: vk.Format,
    state: *State,
    /// Among the bindless textures, for the colour, which is copied from it.
    descriptor: u32 = 0,
};

/// The scene's drawing, which glass pauses and goes on with.
pub const Rendering = struct {
    color: Attachment,
    depth: Attachment,
    extent: vk.Extent2D,
};

/// What making the glass images needs.
pub const Gpu = struct {
    context: *const Context,
    allocator: *GpuAllocator,
    textures: *const Textures,
    pipeline_cache: vk.PipelineCache,
    /// Frames submitted, for freeing images long unused.
    submitted: u64,
};

/// Of the scene being recorded.
const Scene = struct {
    rendering: Rendering,
    gpu: Gpu,
    /// Made at the first glass.
    set: ?*GlassTargets.Set = null,
    /// What was drawn since the copy behind was last brought up to date.
    dirty: Rect,
    depth_copied: bool = false,
};

/// How many wavelengths dispersive glass is followed at unless changed
/// with `Renderer.setGlassSpectrumSamples`.
pub const spectrum_samples_default = 8;
/// The most wavelengths glass may be followed at.
pub const spectrum_samples_max = 32;

targets: GlassTargets,
/// Made at the first glass.
chain: ?GlassChain = null,
scene: ?Scene = null,
/// 1 to `spectrum_samples_max`; 1 disperses nothing.
spectrum_samples: u32 = spectrum_samples_default,

pub fn init(gpa: std.mem.Allocator) GlassPass {
    return .{ .targets = .init(gpa) };
}

pub fn deinit(pass: *GlassPass, context: *const Context, allocator: *GpuAllocator) void {
    if (pass.chain) |*chain| {
        pass.targets.deinit(context, allocator, chain);
        chain.deinit(&context.device);
    }
}

/// Starts a scene drawn into `rendering`, of which nothing is copied yet.
pub fn beginScene(pass: *GlassPass, gpu: Gpu, rendering: Rendering) void {
    pass.scene = .{ .rendering = rendering, .gpu = gpu, .dirty = .whole(rendering.extent) };
}

/// Ends the scene; glass drawn after reads no copy.
pub fn endScene(pass: *GlassPass) void {
    pass.scene = null;
}

/// Whether glass can read what is behind it in this scene.
pub fn canCopy(pass: *const GlassPass) bool {
    return pass.scene != null;
}

/// Notes that `rect` was drawn over, so the next glass copies it again.
pub fn drew(pass: *GlassPass, rect: Rect) void {
    const scene = &(pass.scene orelse return);
    scene.dirty = scene.dirty.merged(rect);
}

/// Notes that solid things were drawn over the scene, so the next glass
/// copies its colour and depth again.
pub fn drewSolids(pass: *GlassPass) void {
    const scene = &(pass.scene orelse return);
    scene.dirty = .whole(scene.rendering.extent);
    scene.depth_copied = false;
}

/// Pauses the scene's drawing, making the glass images if they are the
/// first. Then `refresh`, peel layers with `beginPeel`, draw back faces with
/// `beginBack`, and go on with `proceed`.
pub fn pause(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) GlassTargets.Error!void {
    const scene = &(pass.scene orelse unreachable); // callers check `canCopy`
    vkd.cmdEndRendering(command_buffer);
    if (scene.set == null) {
        const gpu = scene.gpu;
        if (pass.chain == null) pass.chain = try .init(pass.targets.gpa, &gpu.context.device, gpu.pipeline_cache, gpu.textures.set_layout);
        scene.set = try pass.targets.get(gpu.context, gpu.allocator, gpu.textures, &pass.chain.?, scene.rendering.extent, scene.rendering.color.format, gpu.submitted);
    }
    if (!scene.depth_copied) {
        copyDepth(vkd, command_buffer, scene.rendering, scene.set.?);
        scene.depth_copied = true;
    }
}

/// Brings the copy behind up to date with what was drawn since; paused only.
pub fn refresh(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    const scene = &pass.scene.?;
    const dirty = scene.dirty.clamped(scene.rendering.extent);
    if (!dirty.isEmpty()) pass.copyBehind(vkd, command_buffer, dirty);
    scene.dirty = .empty;
}

/// Begins drawing back faces into the glass's back-face image, the nearest
/// kept, both cleared in `rects`; paused only. They are tested against the
/// scene's depth by their shader, through `Peel.scene`.
pub fn beginBack(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, rects: []const Rect) void {
    const scene = &pass.scene.?;
    const set = scene.set.?;
    use(vkd, command_buffer, set.back.handle, &set.back.state, .{ .color = true }, State.color, 1);
    use(vkd, command_buffer, set.back_depth.handle, &set.back_depth.state, .{ .depth = true }, State.depth, 1);
    const color_attachments = [_]vk.RenderingAttachmentInfo{attachment(set.back.view, .color_attachment_optimal)};
    const depth_attachment = attachment(set.back_depth.view, .depth_attachment_optimal);
    beginRendering(vkd, command_buffer, scene.rendering.extent, &color_attachments, &depth_attachment);
    clear(vkd, command_buffer, &.{
        .{ .aspect_mask = .{ .color = true }, .color_attachment = 0, .clear_value = .{ .color = .{ .float_32 = .{ 0, 0, 0, 0 } } } },
        .{ .aspect_mask = .{ .depth = true }, .color_attachment = 0, .clear_value = .{ .depth_stencil = .{ .depth = depth.clear_depth, .stencil = 0 } } },
    }, rects, scene.rendering.extent);
}

/// Which of the two peel images a layer is peeled into: they take turns.
pub const PeelImage = u1;

/// Begins peeling a layer into peel image `which`, cleared in `rects` to
/// none and kept elsewhere, keeping the farthest depth drawn; paused only.
/// Draws there read the other one, the layer peeled before, through `Peel.farther`.
pub fn beginPeel(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, which: PeelImage, rects: []const Rect) void {
    const scene = &pass.scene.?;
    const image = &scene.set.?.peel[which];
    use(vkd, command_buffer, image.handle, &image.state, .{ .depth = true }, State.depth, 1);
    const depth_attachment = attachment(image.view, .depth_attachment_optimal);
    beginRendering(vkd, command_buffer, scene.rendering.extent, &.{}, &depth_attachment);
    clear(vkd, command_buffer, &.{
        .{ .aspect_mask = .{ .depth = true }, .color_attachment = 0, .clear_value = .{ .depth_stencil = .{ .depth = no_layer, .stencil = 0 } } },
    }, rects, scene.rendering.extent);
}

/// Ends peeling into `which`, which draws then read.
pub fn endPeel(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, which: PeelImage) void {
    const image = &pass.scene.?.set.?.peel[which];
    vkd.cmdEndRendering(command_buffer);
    use(vkd, command_buffer, image.handle, &image.state, .{ .depth = true }, State.sampled, 1);
}

/// The depth a peel image holds where no layer was found: the nearest
/// there is, so nothing is nearer and everything is farther.
pub const no_layer: f32 = 1;

/// The descriptor slot of peel image `which`, for `MaterialSections.Peel`.
pub fn peelSlot(pass: *const GlassPass, which: PeelImage) u32 {
    return Textures.glassDescriptor(pass.scene.?.set.?.peel[which].slot);
}

/// The descriptor slot of the copy of the scene's depth, for `MaterialSections.Peel.scene`.
pub fn sceneDepthSlot(pass: *const GlassPass) u32 {
    return Textures.glassDescriptor(pass.scene.?.set.?.behind_depth.slot);
}

/// Ends drawing back faces, which glass then reads.
pub fn endBack(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    const set = pass.scene.?.set.?;
    vkd.cmdEndRendering(command_buffer);
    use(vkd, command_buffer, set.back.handle, &set.back.state, .{ .color = true }, State.sampled, 1);
}

/// Goes on with the scene's drawing where `pause` left it.
pub fn proceed(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    const rendering = pass.scene.?.rendering;
    use(vkd, command_buffer, rendering.color.image, rendering.color.state, .{ .color = true }, State.color, 1);
    use(vkd, command_buffer, rendering.depth.image, rendering.depth.state, .{ .depth = true }, State.depth, 1);
    const color_attachments = [_]vk.RenderingAttachmentInfo{attachment(rendering.color.view, .color_attachment_optimal)};
    const depth_attachment = attachment(rendering.depth.view, .depth_attachment_optimal);
    beginRendering(vkd, command_buffer, rendering.extent, &color_attachments, &depth_attachment);
}

fn beginRendering(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, extent: vk.Extent2D, color_attachments: []const vk.RenderingAttachmentInfo, depth_attachment: *const vk.RenderingAttachmentInfo) void {
    vkd.cmdBeginRendering(command_buffer, &.{
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = extent },
        .layer_count = 1,
        .view_mask = 0,
        .color_attachment_count = @intCast(color_attachments.len),
        .p_color_attachments = color_attachments.ptr,
        .p_depth_attachment = depth_attachment,
    });
}

/// Clears `attachments` in `rects`, within `extent`.
fn clear(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, attachments: []const vk.ClearAttachment, rects: []const Rect, extent: vk.Extent2D) void {
    var areas: [clear_rects_max]vk.ClearRect = undefined;
    var count: usize = 0;
    for (rects) |rect| {
        const area = rect.clamped(extent);
        if (area.isEmpty()) continue;
        areas[count] = clearRect(area);
        count += 1;
        if (count < areas.len) continue;
        vkd.cmdClearAttachments(command_buffer, attachments, &areas);
        count = 0;
    }
    if (count > 0) vkd.cmdClearAttachments(command_buffer, attachments, areas[0..count]);
}

/// Rects cleared by one command.
const clear_rects_max = 8;

fn clearRect(area: Rect) vk.ClearRect {
    return .{
        .rect = .{ .offset = .{ .x = area.x0, .y = area.y0 }, .extent = .{ .width = @intCast(area.x1 - area.x0), .height = @intCast(area.y1 - area.y0) } },
        .base_array_layer = 0,
        .layer_count = 1,
    };
}

/// What glass in `layer`, covering `rect`, reads of the frame, drawn into `viewport`.
pub fn frame(pass: *const GlassPass, layer: DrawList.Layer, viewport: vk.Viewport, rect: Rect) MaterialSections.Glass {
    const scene = pass.scene orelse return .{};
    const set = scene.set orelse return .{};
    const extent = scene.rendering.extent;
    const range = layerRange(layer);
    return .{
        .viewport = .{ viewport.x, viewport.y, viewport.width, viewport.height },
        .inverse_size = .{ 1 / @as(f32, @floatFromInt(extent.width)), 1 / @as(f32, @floatFromInt(extent.height)) },
        .depth_min = range.min,
        .depth_scale = range.max - range.min,
        .behind = Textures.glassDescriptor(set.behind.slot),
        .behind_depth = Textures.glassDescriptor(set.behind_depth.slot),
        .back = Textures.glassDescriptor(set.back.slot),
        .behind_last_level = @floatFromInt(set.behind_levels - 1),
        .rect = .{ @floatFromInt(rect.x0), @floatFromInt(rect.y0), @floatFromInt(rect.x1), @floatFromInt(rect.y1) },
        .spectrum_samples = pass.spectrum_samples,
    };
}

/// The depth range of `layer`, as `depth.layerViewport` narrows it.
fn layerRange(layer: DrawList.Layer) struct { min: f32, max: f32 } {
    const full: vk.Viewport = .{ .x = 0, .y = 0, .width = 1, .height = 1, .min_depth = 0, .max_depth = 1 };
    const narrowed = depth.layerViewport(full, layer);
    return .{ .min = narrowed.min_depth, .max = narrowed.max_depth };
}

/// The pixels of a target that `box`, placed by `transform`, may cover as
/// `view_projection` sees it drawn into `viewport`; all of `extent` when
/// part of it is behind the camera.
pub fn pixelRect(box: Aabb, transform: Mat4, view_projection: Mat4, viewport: vk.Viewport, extent: vk.Extent2D) Rect {
    const clip_from_object = transform.mul(view_projection);
    var low: [2]f32 = .{ std.math.inf(f32), std.math.inf(f32) };
    var high: [2]f32 = .{ -std.math.inf(f32), -std.math.inf(f32) };
    for (0..8) |corner| {
        const p: Vec3 = .{
            .x = if (corner & 1 == 0) box.min.x else box.max.x,
            .y = if (corner & 2 == 0) box.min.y else box.max.y,
            .z = if (corner & 4 == 0) box.min.z else box.max.z,
        };
        const clip = clip_from_object.transformPoint4(p);
        if (clip[3] <= 1e-4) return .whole(extent);
        const pixel = [2]f32{
            viewport.x + (clip[0] / clip[3] + 1) * 0.5 * viewport.width,
            viewport.y + (clip[1] / clip[3] + 1) * 0.5 * viewport.height,
        };
        for (0..2) |axis| {
            low[axis] = @min(low[axis], pixel[axis]);
            high[axis] = @max(high[axis], pixel[axis]);
        }
    }
    // A pixel more, for the edge pixels a triangle touches but whose centre it misses.
    const grown: Rect = .{
        .x0 = @intFromFloat(@max(@floor(low[0]) - 1, -1)),
        .y0 = @intFromFloat(@max(@floor(low[1]) - 1, -1)),
        .x1 = @intFromFloat(@min(@ceil(high[0]) + 1, @as(f32, @floatFromInt(extent.width)) + 1)),
        .y1 = @intFromFloat(@min(@ceil(high[1]) + 1, @as(f32, @floatFromInt(extent.height)) + 1)),
    };
    return grown.clamped(extent);
}

fn copyDepth(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, rendering: Rendering, set: *GlassTargets.Set) void {
    const depth_aspect: vk.ImageAspectFlags = .{ .depth = true };
    use(vkd, command_buffer, rendering.depth.image, rendering.depth.state, depth_aspect, State.copy_from, 1);
    use(vkd, command_buffer, set.behind_depth.handle, &set.behind_depth.state, depth_aspect, State.copy_to, 1);
    const layers: vk.ImageSubresourceLayers = .{ .aspect_mask = depth_aspect, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 };
    const regions = [_]vk.ImageCopy2{.{
        .src_subresource = layers,
        .src_offset = .{ .x = 0, .y = 0, .z = 0 },
        .dst_subresource = layers,
        .dst_offset = .{ .x = 0, .y = 0, .z = 0 },
        .extent = .{ .width = rendering.extent.width, .height = rendering.extent.height, .depth = 1 },
    }};
    vkd.cmdCopyImage2(command_buffer, &.{
        .src_image = rendering.depth.image,
        .src_image_layout = .transfer_src_optimal,
        .dst_image = set.behind_depth.handle,
        .dst_image_layout = .transfer_dst_optimal,
        .region_count = regions.len,
        .p_regions = &regions,
    });
    use(vkd, command_buffer, set.behind_depth.handle, &set.behind_depth.state, depth_aspect, State.sampled, 1);
}

/// The copy behind as `GlassChain` writes it and as glass then samples
/// it, in the one layout both may use.
const chain_writes: State = .{
    .stage = .{ .compute_shader = true },
    .access = .{ .shader_storage_read = true, .shader_storage_write = true },
    .layout = .general,
    .writes = true,
};
const chain_sampled: State = .{
    .stage = .{ .fragment_shader = true },
    .access = .{ .shader_sampled_read = true },
    .layout = .general,
};
/// The scene's colour as `GlassChain` copies it.
const copied_from: State = .{
    .stage = .{ .compute_shader = true },
    .access = .{ .shader_sampled_read = true },
    .layout = .shader_read_only_optimal,
};

/// Copies `dirty` of the scene into the copy behind and remakes its
/// smaller levels there, so rougher glass can read a blurrier one.
fn copyBehind(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, dirty: Rect) void {
    const scene = &pass.scene.?;
    const set = scene.set.?;
    const color_aspect: vk.ImageAspectFlags = .{ .color = true };
    use(vkd, command_buffer, scene.rendering.color.image, scene.rendering.color.state, color_aspect, copied_from, 1);
    use(vkd, command_buffer, set.behind.handle, &set.behind.state, color_aspect, chain_writes, set.behind_levels);
    pass.chain.?.record(vkd, command_buffer, .{
        .textures = scene.gpu.textures.set,
        .set = set.chain_set,
        .source = scene.rendering.color.descriptor,
        .extent = set.extent,
        .levels = set.behind_levels,
        .dirty = .{ dirty.x0, dirty.y0, dirty.x1, dirty.y1 },
    });
    use(vkd, command_buffer, set.behind.handle, &set.behind.state, color_aspect, chain_sampled, set.behind_levels);
}

fn attachment(view: vk.ImageView, layout: vk.ImageLayout) vk.RenderingAttachmentInfo {
    return .{
        .image_view = view,
        .image_layout = layout,
        .resolve_mode = .{},
        .resolve_image_layout = .undefined,
        .load_op = .load,
        .store_op = .store,
        .clear_value = .{ .color = .{ .float_32 = .{ 0, 0, 0, 0 } } },
    };
}

/// Makes `image`'s first `levels` levels, in `state`, ready for `to`, keeping what they hold.
fn use(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, image: vk.Image, state: *State, aspect: vk.ImageAspectFlags, to: State, levels: u32) void {
    const between = Targets.barrierBetween(state.*, to, false) orelse {
        state.* = Targets.joined(state.*, to);
        return;
    };
    barrier.transition(vkd, command_buffer, image, .{
        .src_stage_mask = between.src.stage,
        .src_access_mask = between.src.access,
        .dst_stage_mask = between.dst.stage,
        .dst_access_mask = between.dst.access,
        .old_layout = between.src.layout,
        .new_layout = between.dst.layout,
        .level_count = levels,
        .aspect = aspect,
    });
    state.* = to;
}

const testing = std.testing;

test "a box's rect covers its corners on screen, a pixel more, inside the target" {
    const view: Mat4 = .lookTo(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 });
    const view_projection = view.mul(.perspective(std.math.pi / 2.0, 1, 0.1));
    // Flipped, as scenes are drawn.
    const viewport: vk.Viewport = .{ .x = 0, .y = 100, .width = 100, .height = -100, .min_depth = 0, .max_depth = 1 };
    const extent: vk.Extent2D = .{ .width = 100, .height = 100 };
    const box: Aabb = .{ .min = .{ .x = -1, .y = -1, .z = 4 }, .max = .{ .x = 1, .y = 1, .z = 4 } };
    const rect = pixelRect(box, .identity, view_projection, viewport, extent);
    try testing.expectEqual(Rect{ .x0 = 36, .y0 = 36, .x1 = 64, .y1 = 64 }, rect);
    const off_side: Aabb = .{ .min = .{ .x = 3, .y = -1, .z = 4 }, .max = .{ .x = 9, .y = 1, .z = 4 } };
    try testing.expectEqual(100, pixelRect(off_side, .identity, view_projection, viewport, extent).x1);
    const around: Aabb = .{ .min = .{ .x = -1, .y = -1, .z = -1 }, .max = .{ .x = 1, .y = 1, .z = 1 } };
    try testing.expectEqual(Rect.whole(extent), pixelRect(around, .identity, view_projection, viewport, extent));
}

test "merging with an empty rect keeps the other" {
    const rect: Rect = .{ .x0 = 1, .y0 = 2, .x1 = 3, .y1 = 4 };
    try testing.expectEqual(rect, Rect.empty.merged(rect));
    try testing.expectEqual(Rect{ .x0 = 0, .y0 = 0, .x1 = 3, .y1 = 6 }, rect.merged(.{ .x1 = 2, .y1 = 6 }));
}
