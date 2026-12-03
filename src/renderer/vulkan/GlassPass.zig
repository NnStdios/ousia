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

    /// `rect` at a level `level` times halved, grown to whole pixels.
    fn atLevel(rect: Rect, level: u5) Rect {
        const size: i32 = @as(i32, 1) << level;
        return .{
            .x0 = @divFloor(rect.x0, size),
            .y0 = @divFloor(rect.y0, size),
            .x1 = @divFloor(rect.x1 + size - 1, size),
            .y1 = @divFloor(rect.y1 + size - 1, size),
        };
    }

    fn clamped(rect: Rect, extent: vk.Extent2D) Rect {
        return .{
            .x0 = std.math.clamp(rect.x0, 0, @as(i32, @intCast(extent.width))),
            .y0 = std.math.clamp(rect.y0, 0, @as(i32, @intCast(extent.height))),
            .x1 = std.math.clamp(rect.x1, 0, @as(i32, @intCast(extent.width))),
            .y1 = std.math.clamp(rect.y1, 0, @as(i32, @intCast(extent.height))),
        };
    }

    fn offset(rect: Rect) vk.Offset3D {
        return .{ .x = rect.x0, .y = rect.y0, .z = 0 };
    }

    fn extent3d(rect: Rect) vk.Extent3D {
        return .{ .width = @intCast(rect.x1 - rect.x0), .height = @intCast(rect.y1 - rect.y0), .depth = 1 };
    }
};

/// One of the images the scene is drawn into.
pub const Attachment = struct {
    image: vk.Image,
    view: vk.ImageView,
    format: vk.Format,
    state: *State,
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
scene: ?Scene = null,
/// 1 to `spectrum_samples_max`; 1 disperses nothing.
spectrum_samples: u32 = spectrum_samples_default,

pub fn init(gpa: std.mem.Allocator) GlassPass {
    return .{ .targets = .init(gpa) };
}

pub fn deinit(pass: *GlassPass, context: *const Context, allocator: *GpuAllocator) void {
    pass.targets.deinit(context, allocator);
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

/// Pauses the scene's drawing, making the glass images if they are the
/// first. Then `refresh`, peel layers with `beginPeel`, draw back faces with
/// `beginBack`, and go on with `proceed`.
pub fn pause(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) GlassTargets.Error!void {
    const scene = &(pass.scene orelse unreachable); // callers check `canCopy`
    vkd.cmdEndRendering(command_buffer);
    if (scene.set == null) {
        const gpu = scene.gpu;
        scene.set = try pass.targets.get(gpu.context, gpu.allocator, gpu.textures, scene.rendering.extent, scene.rendering.color.format, gpu.submitted);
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
    if (!dirty.isEmpty()) copyBehind(vkd, command_buffer, scene.rendering, scene.set.?, dirty);
    scene.dirty = .empty;
}

/// Begins drawing back faces into the glass's back-face image, the nearest
/// kept, both cleared in `rect`; paused only. They are tested against the
/// scene's depth by their shader, through `Peel.scene`.
pub fn beginBack(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, rect: Rect) void {
    const scene = &pass.scene.?;
    const set = scene.set.?;
    use(vkd, command_buffer, set.back.handle, &set.back.state, .{ .color = true }, State.color, 1);
    use(vkd, command_buffer, set.back_depth.handle, &set.back_depth.state, .{ .depth = true }, State.depth, 1);
    const color_attachments = [_]vk.RenderingAttachmentInfo{attachment(set.back.view, .color_attachment_optimal)};
    const depth_attachment = attachment(set.back_depth.view, .depth_attachment_optimal);
    beginRendering(vkd, command_buffer, scene.rendering.extent, &color_attachments, &depth_attachment);
    const area = rect.clamped(scene.rendering.extent);
    if (area.isEmpty()) return;
    vkd.cmdClearAttachments(command_buffer, &.{
        .{ .aspect_mask = .{ .color = true }, .color_attachment = 0, .clear_value = .{ .color = .{ .float_32 = .{ 0, 0, 0, 0 } } } },
        .{ .aspect_mask = .{ .depth = true }, .color_attachment = 0, .clear_value = .{ .depth_stencil = .{ .depth = depth.clear_depth, .stencil = 0 } } },
    }, &.{clearRect(area)});
}

/// Which of the two peel images a layer is peeled into: they take turns.
pub const PeelImage = u1;

/// Begins peeling a layer into peel image `which`, cleared in `rect` to
/// none, keeping the farthest depth drawn; paused only. Draws there read
/// the other one, the layer peeled before, through `Peel.farther`.
pub fn beginPeel(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, which: PeelImage, rect: Rect) void {
    const scene = &pass.scene.?;
    const image = &scene.set.?.peel[which];
    use(vkd, command_buffer, image.handle, &image.state, .{ .depth = true }, State.depth, 1);
    const depth_attachment = attachment(image.view, .depth_attachment_optimal);
    beginRendering(vkd, command_buffer, scene.rendering.extent, &.{}, &depth_attachment);
    const area = rect.clamped(scene.rendering.extent);
    if (area.isEmpty()) return;
    vkd.cmdClearAttachments(command_buffer, &.{
        .{ .aspect_mask = .{ .depth = true }, .color_attachment = 0, .clear_value = .{ .depth_stencil = .{ .depth = no_layer, .stencil = 0 } } },
    }, &.{clearRect(area)});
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

/// Copies `dirty` of the scene into the copy behind and halves it level by
/// level, so rougher glass can read a blurrier one.
fn copyBehind(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, rendering: Rendering, set: *GlassTargets.Set, dirty: Rect) void {
    const color_aspect: vk.ImageAspectFlags = .{ .color = true };
    const behind = &set.behind;
    use(vkd, command_buffer, rendering.color.image, rendering.color.state, color_aspect, State.copy_from, 1);
    use(vkd, command_buffer, behind.handle, &behind.state, color_aspect, State.copy_to, set.behind_levels);
    const base: vk.ImageSubresourceLayers = .{ .aspect_mask = color_aspect, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 };
    const regions = [_]vk.ImageCopy2{.{
        .src_subresource = base,
        .src_offset = dirty.offset(),
        .dst_subresource = base,
        .dst_offset = dirty.offset(),
        .extent = dirty.extent3d(),
    }};
    vkd.cmdCopyImage2(command_buffer, &.{
        .src_image = rendering.color.image,
        .src_image_layout = .transfer_src_optimal,
        .dst_image = behind.handle,
        .dst_image_layout = .transfer_dst_optimal,
        .region_count = regions.len,
        .p_regions = &regions,
    });
    var level: u32 = 1;
    while (level < set.behind_levels) : (level += 1) {
        barrier.transition(vkd, command_buffer, behind.handle, .{
            .src_stage_mask = .{ .all_transfer = true },
            .src_access_mask = .{ .transfer_write = true },
            .dst_stage_mask = .{ .all_transfer = true },
            .dst_access_mask = .{ .transfer_read = true },
            .old_layout = .transfer_dst_optimal,
            .new_layout = .transfer_src_optimal,
            .base_level = level - 1,
        });
        halve(vkd, command_buffer, behind.handle, set.extent, dirty, @intCast(level));
    }
    // Every level but the last is a copy source now; the last was only written.
    const last = set.behind_levels - 1;
    if (last > 0) {
        barrier.transition(vkd, command_buffer, behind.handle, .{
            .src_stage_mask = .{ .all_transfer = true },
            .src_access_mask = .{},
            .dst_stage_mask = .{ .fragment_shader = true },
            .dst_access_mask = .{ .shader_sampled_read = true },
            .old_layout = .transfer_src_optimal,
            .new_layout = .shader_read_only_optimal,
            .level_count = last,
        });
    }
    barrier.transition(vkd, command_buffer, behind.handle, .{
        .src_stage_mask = .{ .all_transfer = true },
        .src_access_mask = .{ .transfer_write = true },
        .dst_stage_mask = .{ .fragment_shader = true },
        .dst_access_mask = .{ .shader_sampled_read = true },
        .old_layout = .transfer_dst_optimal,
        .new_layout = .shader_read_only_optimal,
        .base_level = last,
    });
    behind.state = State.sampled;
}

/// Fills `dirty`'s share of level `level` from the level above it.
fn halve(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, image: vk.Image, extent: vk.Extent2D, dirty: Rect, level: u5) void {
    const larger_extent = levelExtent(extent, level - 1);
    const smaller_extent = levelExtent(extent, level);
    const smaller = dirty.atLevel(level).clamped(smaller_extent);
    // An odd width or height leaves pixels at the edge that no texel of a smaller level holds.
    if (smaller.isEmpty()) return;
    // The pixels of the larger level the smaller ones are made of.
    const larger = (Rect{ .x0 = smaller.x0 * 2, .y0 = smaller.y0 * 2, .x1 = smaller.x1 * 2, .y1 = smaller.y1 * 2 }).clamped(larger_extent);
    const regions = [_]vk.ImageBlit2{.{
        .src_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = level - 1, .base_array_layer = 0, .layer_count = 1 },
        .src_offsets = .{ .{ .x = larger.x0, .y = larger.y0, .z = 0 }, .{ .x = larger.x1, .y = larger.y1, .z = 1 } },
        .dst_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = level, .base_array_layer = 0, .layer_count = 1 },
        .dst_offsets = .{ .{ .x = smaller.x0, .y = smaller.y0, .z = 0 }, .{ .x = smaller.x1, .y = smaller.y1, .z = 1 } },
    }};
    vkd.cmdBlitImage2(command_buffer, &.{
        .src_image = image,
        .src_image_layout = .transfer_src_optimal,
        .dst_image = image,
        .dst_image_layout = .transfer_dst_optimal,
        .region_count = regions.len,
        .p_regions = &regions,
        .filter = .linear,
    });
}

fn levelExtent(extent: vk.Extent2D, level: u5) vk.Extent2D {
    return .{ .width = @max(extent.width >> level, 1), .height = @max(extent.height >> level, 1) };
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

test "a rect at a smaller level holds every pixel it touched" {
    const rect: Rect = .{ .x0 = 3, .y0 = 4, .x1 = 9, .y1 = 5 };
    try testing.expectEqual(Rect{ .x0 = 1, .y0 = 2, .x1 = 5, .y1 = 3 }, rect.atLevel(1));
    try testing.expectEqual(Rect{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 1 }, rect.atLevel(3));
}

test "merging with an empty rect keeps the other" {
    const rect: Rect = .{ .x0 = 1, .y0 = 2, .x1 = 3, .y1 = 4 };
    try testing.expectEqual(rect, Rect.empty.merged(rect));
    try testing.expectEqual(Rect{ .x0 = 0, .y0 = 0, .x1 = 3, .y1 = 6 }, rect.merged(.{ .x1 = 2, .y1 = 6 }));
}
