//! The images the window shows: format, size, image count, and present mode
//! choice, plus an image view and a "render finished" semaphore per image.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");

const log = core.log;

/// Owns the swapchain and its per-image views and semaphores; free with
/// `deinit` once the GPU is idle. Main thread only.
pub const Swapchain = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{ SwapchainCreateFailed, PresentUnsupported } || std.mem.Allocator.Error;

handle: vk.SwapchainKHR,
format: vk.Format,
present_mode: vk.PresentModeKHR,
extent: vk.Extent2D,
/// Whether the images accept transfer writes (clears and blits), which the
/// scaling pass needs; only colour-attachment use is guaranteed.
transfer_dst: bool,
/// Whether the images can be copied from, as glass drawn straight into them needs.
transfer_src: bool,
images: []vk.Image,
views: []vk.ImageView,
/// Signalled when rendering to the image with the same index is done.
/// One per image, not per frame: an image's present may still be pending
/// when the frame slot comes round again.
render_finished: []vk.Semaphore,

/// Creates a swapchain of `wanted` pixels (the window's drawable size, which
/// must be nonzero), replacing `old` when not null; the caller destroys `old`.
/// `vsync` picks the present mode (see `choosePresentMode`).
pub fn init(
    gpa: std.mem.Allocator,
    context: *const Context,
    surface: vk.SurfaceKHR,
    wanted: vk.Extent2D,
    old: vk.SwapchainKHR,
    vsync: bool,
) Error!Swapchain {
    const vki = context.instance.api();
    const vkd = context.device.api();
    const gpu = &context.gpu;

    const supported = vki.getPhysicalDeviceSurfaceSupportKHR(gpu.handle, gpu.queues.present, surface) catch |err| return failed("querying surface support", err);
    if (supported != .true) {
        log.err(.render, "the present queue cannot present to this window's surface", .{});
        return error.PresentUnsupported;
    }
    const caps = vki.getPhysicalDeviceSurfaceCapabilitiesKHR(gpu.handle, surface) catch |err| return failed("querying surface capabilities", err);
    const formats = vki.getPhysicalDeviceSurfaceFormatsAllocKHR(gpu.handle, surface, gpa) catch |err| return failed("querying surface formats", err);
    defer gpa.free(formats);
    if (formats.len == 0) return failed("querying surface formats", error.NoFormats);
    const present_modes = vki.getPhysicalDeviceSurfacePresentModesAllocKHR(gpu.handle, surface, gpa) catch |err| return failed("querying present modes", err);
    defer gpa.free(present_modes);
    const present_mode = choosePresentMode(present_modes, vsync);

    const surface_format = chooseFormat(formats);
    const extent = chooseExtent(caps, wanted);
    const transfer_dst = caps.supported_usage_flags.transfer_dst;
    const transfer_src = caps.supported_usage_flags.transfer_src;
    const families = [_]u32{ gpu.queues.graphics, gpu.queues.present };
    const shared = gpu.queues.graphics != gpu.queues.present;
    const handle = vkd.createSwapchainKHR(&.{
        .surface = surface,
        .min_image_count = chooseImageCount(caps),
        .image_format = surface_format.format,
        .image_color_space = surface_format.color_space,
        .image_extent = extent,
        .image_array_layers = 1,
        .image_usage = .{ .color_attachment = true, .transfer_dst = transfer_dst, .transfer_src = transfer_src },
        .image_sharing_mode = if (shared) .concurrent else .exclusive,
        .queue_family_index_count = if (shared) families.len else 0,
        .p_queue_family_indices = &families,
        .pre_transform = caps.current_transform,
        .composite_alpha = .{ .opaque_khr = true },
        .present_mode = present_mode,
        .clipped = .true,
        .old_swapchain = old,
    }, null) catch |err| return failed("vkCreateSwapchainKHR", err);
    errdefer vkd.destroySwapchainKHR(handle, null);

    const images = vkd.getSwapchainImagesAllocKHR(handle, gpa) catch |err| return failed("getting swapchain images", err);
    errdefer gpa.free(images);
    const views = try gpa.alloc(vk.ImageView, images.len);
    errdefer gpa.free(views);
    const render_finished = try gpa.alloc(vk.Semaphore, images.len);
    errdefer gpa.free(render_finished);

    var created: usize = 0;
    errdefer for (views[0..created], render_finished[0..created]) |view, semaphore| {
        vkd.destroyImageView(view, null);
        vkd.destroySemaphore(semaphore, null);
    };
    for (images, views, render_finished) |image, *view, *semaphore| {
        view.* = vkd.createImageView(&.{
            .image = image,
            .view_type = .@"2d",
            .format = surface_format.format,
            .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
            .subresource_range = color_range,
        }, null) catch |err| return failed("creating a swapchain image view", err);
        semaphore.* = vkd.createSemaphore(&.{}, null) catch |err| {
            vkd.destroyImageView(view.*, null);
            return failed("creating a swapchain semaphore", err);
        };
        created += 1;
    }

    log.debug(.render, "swapchain {d}x{d}, {d} images, {t}, {t}", .{ extent.width, extent.height, images.len, surface_format.format, present_mode });
    return .{
        .handle = handle,
        .format = surface_format.format,
        .present_mode = present_mode,
        .extent = extent,
        .transfer_dst = transfer_dst,
        .transfer_src = transfer_src,
        .images = images,
        .views = views,
        .render_finished = render_finished,
    };
}

/// Destroys the swapchain and its views and semaphores. The GPU must be
/// done with them (wait for the device to idle first).
pub fn deinit(swapchain: *Swapchain, gpa: std.mem.Allocator, context: *const Context) void {
    const vkd = context.device.api();
    for (swapchain.views, swapchain.render_finished) |view, semaphore| {
        vkd.destroyImageView(view, null);
        vkd.destroySemaphore(semaphore, null);
    }
    vkd.destroySwapchainKHR(swapchain.handle, null);
    gpa.free(swapchain.render_finished);
    gpa.free(swapchain.views);
    gpa.free(swapchain.images);
}

/// The whole of a single-mip, single-layer colour image.
pub const color_range: vk.ImageSubresourceRange = .{
    .aspect_mask = .{ .color = true },
    .base_mip_level = 0,
    .level_count = 1,
    .base_array_layer = 0,
    .layer_count = 1,
};

/// The best filter for copying an image of the window's format into the
/// window, or null when the device cannot.
pub fn blitFilter(swapchain: *const Swapchain, context: *const Context) ?vk.Filter {
    if (!swapchain.transfer_dst) return null;
    const features = context.instance.api().getPhysicalDeviceFormatProperties(context.gpu.handle, swapchain.format).optimal_tiling_features;
    if (!(features.color_attachment and features.blit_src and features.blit_dst)) return null;
    return if (features.sampled_image_filter_linear) .linear else .nearest;
}

/// 8-bit BGRA in sRGB if offered (the common desktop format), else the
/// driver's first choice. `formats` must not be empty.
fn chooseFormat(formats: []const vk.SurfaceFormatKHR) vk.SurfaceFormatKHR {
    for (formats) |format| {
        if (format.format == .b8g8r8a8_srgb and format.color_space == .srgb_nonlinear_khr) return format;
    }
    return formats[0];
}

/// FIFO with `vsync`, which every driver must support. Without it, MAILBOX
/// (no tearing, newest frame shown), else IMMEDIATE (may tear), else FIFO.
fn choosePresentMode(modes: []const vk.PresentModeKHR, vsync: bool) vk.PresentModeKHR {
    if (vsync) return .fifo_khr;
    for ([_]vk.PresentModeKHR{ .mailbox_khr, .immediate_khr }) |wanted| {
        if (std.mem.indexOfScalar(vk.PresentModeKHR, modes, wanted) != null) return wanted;
    }
    return .fifo_khr;
}

/// The surface's fixed size when it has one; otherwise `wanted`, clamped
/// to what the surface allows. Wayland leaves the size to the app.
fn chooseExtent(caps: vk.SurfaceCapabilitiesKHR, wanted: vk.Extent2D) vk.Extent2D {
    const size_set_by_app = std.math.maxInt(u32);
    if (caps.current_extent.width != size_set_by_app) return caps.current_extent;
    return .{
        .width = std.math.clamp(wanted.width, caps.min_image_extent.width, caps.max_image_extent.width),
        .height = std.math.clamp(wanted.height, caps.min_image_extent.height, caps.max_image_extent.height),
    };
}

/// One more than the minimum, so acquiring rarely waits on the compositor;
/// a `max_image_count` of 0 means no limit.
fn chooseImageCount(caps: vk.SurfaceCapabilitiesKHR) u32 {
    const count = caps.min_image_count + 1;
    if (caps.max_image_count == 0) return count;
    return @min(count, caps.max_image_count);
}

fn failed(what: []const u8, err: anyerror) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    log.err(.render, "{s} failed: {t}", .{ what, err });
    return error.SwapchainCreateFailed;
}

fn testCaps() vk.SurfaceCapabilitiesKHR {
    return .{
        .min_image_count = 2,
        .max_image_count = 0,
        .current_extent = .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32) },
        .min_image_extent = .{ .width = 1, .height = 1 },
        .max_image_extent = .{ .width = 4096, .height = 4096 },
        .max_image_array_layers = 1,
        .supported_transforms = .{ .identity_khr = true },
        .current_transform = .{ .identity_khr = true },
        .supported_composite_alpha = .{ .opaque_khr = true },
        .supported_usage_flags = .{ .color_attachment = true },
    };
}

test "chooseExtent follows the surface size, or clamps the window size when the app picks" {
    var caps = testCaps();
    try std.testing.expectEqual(vk.Extent2D{ .width = 2532, .height = 1418 }, chooseExtent(caps, .{ .width = 2532, .height = 1418 }));
    try std.testing.expectEqual(vk.Extent2D{ .width = 4096, .height = 1 }, chooseExtent(caps, .{ .width = 9000, .height = 0 }));
    caps.current_extent = .{ .width = 800, .height = 600 };
    try std.testing.expectEqual(vk.Extent2D{ .width = 800, .height = 600 }, chooseExtent(caps, .{ .width = 2532, .height = 1418 }));
}

test "chooseImageCount adds one and respects the maximum, where 0 means none" {
    var caps = testCaps();
    try std.testing.expectEqual(@as(u32, 3), chooseImageCount(caps));
    caps.max_image_count = 2;
    try std.testing.expectEqual(@as(u32, 2), chooseImageCount(caps));
}

test "choosePresentMode keeps FIFO for vsync and otherwise prefers MAILBOX, then IMMEDIATE" {
    const all = [_]vk.PresentModeKHR{ .fifo_khr, .immediate_khr, .mailbox_khr };
    try std.testing.expectEqual(vk.PresentModeKHR.fifo_khr, choosePresentMode(&all, true));
    try std.testing.expectEqual(vk.PresentModeKHR.mailbox_khr, choosePresentMode(&all, false));
    try std.testing.expectEqual(vk.PresentModeKHR.immediate_khr, choosePresentMode(all[0..2], false));
    try std.testing.expectEqual(vk.PresentModeKHR.fifo_khr, choosePresentMode(all[0..1], false));
}

test "chooseFormat prefers BGRA sRGB and falls back to the first format" {
    const formats = [_]vk.SurfaceFormatKHR{
        .{ .format = .r8g8b8a8_unorm, .color_space = .srgb_nonlinear_khr },
        .{ .format = .b8g8r8a8_srgb, .color_space = .srgb_nonlinear_khr },
    };
    try std.testing.expectEqual(formats[1], chooseFormat(&formats));
    try std.testing.expectEqual(formats[0], chooseFormat(formats[0..1]));
}
