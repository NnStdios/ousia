//! The images shadow maps are drawn into, of suns (`SunShadowPass`) and
//! dynamic lights (`LightShadowPass`): each a stack of square layers of depth
//! with a descriptor in `shadow_maps` of `shaders/sun_shadows.slang`.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const barrier = @import("barrier.zig");
const depth = @import("depth.zig");
const Context = @import("Context.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Textures = @import("Textures.zig");

const log = core.log;

/// Owns the images it `create`s; free with `deinit` once the GPU is idle. Main thread only.
pub const ShadowImages = @This();

pub const Error = error{ShadowMapsFailed} || GpuAllocator.Error;

/// One layered image, all of it readable by shaders between `ready` and any `begin`.
pub const Image = struct {
    handle: vk.Image,
    allocation: GpuAllocator.Allocation,
    /// Of every layer, for sampling.
    view: vk.ImageView,
    layer_views: []vk.ImageView,
    /// Pixels along each side.
    size: u32,
    /// In `shadow_maps`.
    slot: u32,

    pub fn layerCount(image: Image) u32 {
        return @intCast(image.layer_views.len);
    }

    /// Puts every layer in the layout it is sampled in, as shaders may name
    /// one never drawn. Call once, before anything else is recorded with it.
    pub fn ready(image: Image, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
        barrier.transition(vkd, command_buffer, image.handle, .{
            .dst_stage_mask = sampled.stage,
            .dst_access_mask = sampled.access,
            .old_layout = .undefined,
            .new_layout = sampled.layout,
            .layer_count = image.layerCount(),
            .aspect = .{ .depth = true },
        });
    }

    /// Begins drawing into a cleared layer, once the last frames have read it.
    pub fn begin(image: Image, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, layer: usize) void {
        barrier.transition(vkd, command_buffer, image.handle, .{
            .src_stage_mask = sampled.stage,
            .dst_stage_mask = drawn_stages,
            .dst_access_mask = .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true },
            .old_layout = .undefined,
            .new_layout = .depth_attachment_optimal,
            .base_layer = @intCast(layer),
            .aspect = .{ .depth = true },
        });
        const area: vk.Rect2D = .{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = image.size, .height = image.size } };
        vkd.cmdBeginRendering(command_buffer, &.{
            .render_area = area,
            .layer_count = 1,
            .view_mask = 0,
            .p_depth_attachment = &.{
                .image_view = image.layer_views[layer],
                .image_layout = .depth_attachment_optimal,
                .resolve_mode = .{},
                .resolve_image_layout = .undefined,
                .load_op = .clear,
                .store_op = .store,
                .clear_value = .{ .depth_stencil = .{ .depth = depth.clear_depth, .stencil = 0 } },
            },
        });
        const pixels: f32 = @floatFromInt(image.size);
        // Not flipped, so a layer's place 0 to 1 is where it is sampled.
        vkd.cmdSetViewport(command_buffer, 0, &.{.{ .x = 0, .y = 0, .width = pixels, .height = pixels, .min_depth = 0, .max_depth = 1 }});
        vkd.cmdSetScissor(command_buffer, 0, &.{area});
    }

    /// Ends the drawing `begin` began.
    pub fn end(image: Image, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, layer: usize) void {
        vkd.cmdEndRendering(command_buffer);
        barrier.transition(vkd, command_buffer, image.handle, .{
            .src_stage_mask = drawn_stages,
            .src_access_mask = .{ .depth_stencil_attachment_write = true },
            .dst_stage_mask = sampled.stage,
            .dst_access_mask = sampled.access,
            .old_layout = .depth_attachment_optimal,
            .new_layout = sampled.layout,
            .base_layer = @intCast(layer),
            .aspect = .{ .depth = true },
        });
    }
};

const Retired = struct {
    image: Image,
    /// Frames submitted when it was last wanted.
    at: u64,
};

/// How shadow maps wait to be sampled.
const sampled: struct { stage: vk.PipelineStageFlags2, access: vk.AccessFlags2, layout: vk.ImageLayout } = .{
    // Compute too, for `GroundFogSim` finding what of the fog a light reaches.
    .stage = .{ .fragment_shader = true, .compute_shader = true },
    .access = .{ .shader_sampled_read = true },
    .layout = .shader_read_only_optimal,
};
const drawn_stages: vk.PipelineStageFlags2 = .{ .early_fragment_tests = true, .late_fragment_tests = true };

gpa: std.mem.Allocator,
/// Of every image.
format: vk.Format,
free_slots: std.StaticBitSet(Textures.shadow_maps_max) = .full,
retired: std.ArrayList(Retired) = .empty,

pub fn init(gpa: std.mem.Allocator, context: *const Context) ShadowImages {
    return .{ .gpa = gpa, .format = depth.shadowFormat(context) };
}

/// Frees the retired images; `destroy` the others first.
pub fn deinit(images: *ShadowImages, context: *const Context, allocator: *GpuAllocator) void {
    for (images.retired.items) |retired| images.destroy(context, allocator, retired.image);
    images.retired.deinit(images.gpa);
}

/// Makes an image of `layer_count` layers of `size` pixels a side.
pub fn create(images: *ShadowImages, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, size: u32, layer_count: u32) Error!Image {
    const vkd = context.device.api();
    const slot = images.free_slots.findFirstSet() orelse return failed("finding a descriptor", error.TooManyMaps);
    const handle = vkd.createImage(&.{
        .image_type = .@"2d",
        .format = images.format,
        .extent = .{ .width = size, .height = size, .depth = 1 },
        .mip_levels = 1,
        .array_layers = layer_count,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        .usage = .{ .sampled = true, .depth_stencil_attachment = true },
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null) catch |err| return failed("creating a map", err);
    errdefer vkd.destroyImage(handle, null);
    const allocation = try allocator.alloc(vkd.getImageMemoryRequirements(handle), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindImageMemory(handle, allocation.memory, allocation.offset) catch |err| return failed("binding a map's memory", err);

    const layer_views = try images.gpa.alloc(vk.ImageView, layer_count);
    @memset(layer_views, .null);
    var image: Image = .{ .handle = handle, .allocation = allocation, .view = .null, .layer_views = layer_views, .size = size, .slot = @intCast(slot) };
    errdefer images.destroyViews(vkd, image);
    image.view = try images.createView(vkd, handle, .@"2d_array", 0, layer_count);
    for (layer_views, 0..) |*view, i| view.* = try images.createView(vkd, handle, .@"2d", @intCast(i), 1);
    textures.writeShadowMap(vkd, image.slot, image.view);
    images.free_slots.unset(slot);
    return image;
}

fn createView(images: *const ShadowImages, vkd: vk.DeviceProxy, image: vk.Image, view_type: vk.ImageViewType, first_layer: u32, layer_count: u32) Error!vk.ImageView {
    return vkd.createImageView(&.{
        .image = image,
        .view_type = view_type,
        .format = images.format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{ .aspect_mask = .{ .depth = true }, .base_mip_level = 0, .level_count = 1, .base_array_layer = first_layer, .layer_count = layer_count },
    }, null) catch |err| failed("creating a map's view", err);
}

/// Frees `image` once no frame in flight reads it, `submitted` frames in.
pub fn retire(images: *ShadowImages, image: Image, submitted: u64) std.mem.Allocator.Error!void {
    try images.retired.append(images.gpa, .{ .image = image, .at = submitted });
}

/// Frees the retired images no frame in flight still reads.
pub fn collect(images: *ShadowImages, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    var i: usize = 0;
    while (i < images.retired.items.len) {
        if (FrameSync.isRetired(images.retired.items[i].at, submitted)) {
            images.destroy(context, allocator, images.retired.swapRemove(i).image);
        } else i += 1;
    }
}

/// Frees `image` now. The GPU must be done with it.
pub fn destroy(images: *ShadowImages, context: *const Context, allocator: *GpuAllocator, image: Image) void {
    const vkd = context.device.api();
    images.destroyViews(vkd, image);
    vkd.destroyImage(image.handle, null);
    allocator.free(image.allocation);
    images.free_slots.set(image.slot);
}

/// Ones never made are null, which Vulkan ignores.
fn destroyViews(images: *const ShadowImages, vkd: vk.DeviceProxy, image: Image) void {
    vkd.destroyImageView(image.view, null);
    for (image.layer_views) |view| vkd.destroyImageView(view, null);
    images.gpa.free(image.layer_views);
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "shadow maps: {s} failed: {t}", .{ what, err });
    return error.ShadowMapsFailed;
}
