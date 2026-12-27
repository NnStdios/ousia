//! Gets each piece of glass ready to draw: pauses the scene's drawing to
//! copy what is behind the glass, with smaller and blurrier levels, and to
//! draw the glass's back faces, then goes on. Only what was drawn since the
//! last copy is copied again, so glass behind glass, smoke, and sprites is
//! seen through as it is.

const std = @import("std");
const vk = @import("vulkan");
const depth = @import("depth.zig");
const Context = @import("Context.zig");
const GlassChain = @import("GlassChain.zig");
const GlassTargets = @import("GlassTargets.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const MaterialSections = @import("MaterialSections.zig");
const PixelRect = @import("PixelRect.zig");
const SceneRendering = @import("SceneRendering.zig");
const Targets = @import("Targets.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");

const State = Targets.State;
const attachment = SceneRendering.attachment;
const use = SceneRendering.use;

/// Owns the glass images; free with `deinit` once the GPU is done with them. Main thread only.
pub const GlassPass = @This();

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
    rendering: SceneRendering,
    gpu: Gpu,
    /// Made at the first glass.
    set: ?*GlassTargets.Set = null,
    /// What was drawn since the copy behind was last brought up to date.
    dirty: PixelRect,
    depth_copied: bool = false,
    /// What the copy's smaller levels leave out.
    cover: ?GlassChain.Cover = null,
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

/// Frees the glass images no frame used for some seconds, `submitted` frames
/// in. Call after waiting for the fence of the frame about to be recorded.
pub fn collect(pass: *GlassPass, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    if (pass.chain) |*chain| pass.targets.freeUnused(context, allocator, chain, submitted);
}

/// Starts a scene drawn into `rendering`, whose colour has a descriptor, of which nothing is copied yet.
pub fn beginScene(pass: *GlassPass, gpu: Gpu, rendering: SceneRendering) void {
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
pub fn drew(pass: *GlassPass, rect: PixelRect) void {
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

/// Whether the scene goes on without writing depth from now on (`SceneRendering.shares_depth`).
pub fn shareDepth(pass: *GlassPass, shared: bool) void {
    if (pass.scene) |*scene| scene.rendering.shares_depth = shared;
}

/// Pauses the scene's drawing, making the glass images if they are the
/// first. Then `refresh`, peel layers with `beginPeel`, draw back faces with
/// `beginBack`, and go on with `proceed`.
pub fn pause(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) GlassTargets.Error!void {
    const scene = &(pass.scene orelse unreachable); // callers check `canCopy`
    scene.rendering.pause(vkd, command_buffer);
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
/// Its smaller levels leave out what `cover` says, for the glass drawn next
/// alone, as other glass may show it; null leaves nothing out.
pub fn refresh(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, cover: ?GlassChain.Cover) void {
    const scene = &pass.scene.?;
    if (!std.meta.eql(cover, scene.cover)) {
        scene.cover = cover;
        scene.dirty = .whole(scene.rendering.extent);
    }
    const dirty = scene.dirty.clamped(scene.rendering.extent);
    if (!dirty.isEmpty()) pass.copyBehind(vkd, command_buffer, dirty);
    scene.dirty = .empty;
}

/// Begins drawing back faces into the glass's back-face image, the nearest
/// kept, both cleared in `rects`; paused only. Where the
/// scene hides them, their shader takes its depth instead, through `Peel.scene`.
pub fn beginBack(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, rects: []const PixelRect) void {
    const scene = &pass.scene.?;
    const set = scene.set.?;
    use(vkd, command_buffer, set.back.handle, &set.back.state, .{ .color = true }, State.color, 1);
    use(vkd, command_buffer, set.back_depth.handle, &set.back_depth.state, .{ .depth = true }, State.depth, 1);
    const color_attachments = [_]vk.RenderingAttachmentInfo{attachment(set.back.view, .color_attachment_optimal)};
    const depth_attachment = attachment(set.back_depth.view, .depth_attachment_optimal);
    SceneRendering.begin(vkd, command_buffer, whole(scene.rendering), &color_attachments, &depth_attachment);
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
pub fn beginPeel(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, which: PeelImage, rects: []const PixelRect) void {
    const scene = &pass.scene.?;
    const image = &scene.set.?.peel[which];
    use(vkd, command_buffer, image.handle, &image.state, .{ .depth = true }, State.depth, 1);
    const depth_attachment = attachment(image.view, .depth_attachment_optimal);
    SceneRendering.begin(vkd, command_buffer, whole(scene.rendering), &.{}, &depth_attachment);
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
    pass.scene.?.rendering.proceed(vkd, command_buffer);
}

fn whole(rendering: SceneRendering) vk.Rect2D {
    return .{ .offset = .{ .x = 0, .y = 0 }, .extent = rendering.extent };
}

/// Clears `attachments` in `rects`, within `extent`.
fn clear(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, attachments: []const vk.ClearAttachment, rects: []const PixelRect, extent: vk.Extent2D) void {
    var areas: [clear_rects_max]vk.ClearRect = undefined;
    var count: usize = 0;
    for (rects) |rect| {
        const area = rect.clamped(extent);
        if (area.isEmpty()) continue;
        areas[count] = .{ .rect = area.area(), .base_array_layer = 0, .layer_count = 1 };
        count += 1;
        if (count < areas.len) continue;
        vkd.cmdClearAttachments(command_buffer, attachments, &areas);
        count = 0;
    }
    if (count > 0) vkd.cmdClearAttachments(command_buffer, attachments, areas[0..count]);
}

/// Rects cleared by one command.
const clear_rects_max = 8;

/// What glass in `layer`, covering `rect` up to view depth `far`, reads of the frame, drawn into `viewport`.
pub fn frame(pass: *const GlassPass, layer: DrawList.Layer, viewport: vk.Viewport, rect: PixelRect, far: f32) MaterialSections.Glass {
    const scene = pass.scene orelse return .{};
    const set = scene.set orelse return .{};
    const extent = scene.rendering.extent;
    const range = depth.layerRange(layer);
    return .{
        .viewport = .{ viewport.x, viewport.y, viewport.width, viewport.height },
        .inverse_size = .{ 1 / @as(f32, @floatFromInt(extent.width)), 1 / @as(f32, @floatFromInt(extent.height)) },
        .depth_min = range.min,
        .depth_scale = range.max - range.min,
        .behind = Textures.glassDescriptor(set.behind.slot),
        .behind_depth = Textures.glassDescriptor(set.behind_depth.slot),
        .coverage = if (scene.cover != null) Textures.glassDescriptor(set.coverage.slot) else 0,
        .back = Textures.glassDescriptor(set.back.slot),
        .behind_last_level = @floatFromInt(set.behind_levels - 1),
        .rect = .{ @floatFromInt(rect.x0), @floatFromInt(rect.y0), @floatFromInt(rect.x1), @floatFromInt(rect.y1) },
        .spectrum_samples = pass.spectrum_samples,
        .far = far,
    };
}

fn copyDepth(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, rendering: SceneRendering, set: *GlassTargets.Set) void {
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
    use(vkd, command_buffer, set.behind_depth.handle, &set.behind_depth.state, depth_aspect, depth_sampled, 1);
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
/// The copy of the scene's depth, read by `GlassChain` and by glass.
const depth_sampled: State = .{
    .stage = .{ .compute_shader = true, .fragment_shader = true },
    .access = .{ .shader_sampled_read = true },
    .layout = .read_only_optimal,
};
/// The scene's colour as `GlassChain` copies it.
const copied_from: State = .{
    .stage = .{ .compute_shader = true },
    .access = .{ .shader_sampled_read = true },
    .layout = .read_only_optimal,
};

/// Copies `dirty` of the scene into the copy behind and remakes its
/// smaller levels there, so rougher glass can read a blurrier one. Depth is
/// the copy's, taken when solids were last drawn.
fn copyBehind(pass: *GlassPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, dirty: PixelRect) void {
    const scene = &pass.scene.?;
    const set = scene.set.?;
    const color_aspect: vk.ImageAspectFlags = .{ .color = true };
    use(vkd, command_buffer, scene.rendering.color.image, scene.rendering.color.state, color_aspect, copied_from, 1);
    use(vkd, command_buffer, set.behind.handle, &set.behind.state, color_aspect, chain_writes, set.behind_levels);
    const coverage_levels = set.behind_levels - 1;
    if (scene.cover != null and coverage_levels > 0) use(vkd, command_buffer, set.coverage.handle, &set.coverage.state, color_aspect, chain_writes, coverage_levels);
    pass.chain.?.record(vkd, command_buffer, .{
        .textures = scene.gpu.textures.set,
        .set = set.chain_set,
        .source = scene.rendering.color.descriptor.?,
        .depth = Textures.glassDescriptor(set.behind_depth.slot),
        .extent = set.extent,
        .levels = set.behind_levels,
        .dirty = .{ dirty.x0, dirty.y0, dirty.x1, dirty.y1 },
        .cover = scene.cover,
    });
    use(vkd, command_buffer, set.behind.handle, &set.behind.state, color_aspect, chain_sampled, set.behind_levels);
    if (scene.cover != null and coverage_levels > 0) use(vkd, command_buffer, set.coverage.handle, &set.coverage.state, color_aspect, chain_sampled, coverage_levels);
}
