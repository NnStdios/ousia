//! An offscreen colour image the frame is drawn into at the content
//! resolution, before the scaling pass blits it into the swapchain image.

const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Swapchain = @import("Swapchain.zig");

const log = core.log;

/// Owns the image, its view, and its memory; free with `deinit` once the
/// GPU is done with it. Main thread only.
pub const RenderTarget = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{RenderTargetCreateFailed} || GpuAllocator.Error;

image: vk.Image,
view: vk.ImageView,
allocation: GpuAllocator.Allocation,
extent: vk.Extent2D,
format: vk.Format,

/// A colour attachment of `extent` pixels that blits can read. `format`
/// must support colour attachments and blit sources (`blitFilter`).
pub fn init(context: *const Context, allocator: *GpuAllocator, extent: vk.Extent2D, format: vk.Format) Error!RenderTarget {
    const vkd = context.device.api();
    const image = vkd.createImage(&.{
        .image_type = .@"2d",
        .format = format,
        .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
        .mip_levels = 1,
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        .usage = .{ .color_attachment = true, .transfer_src = true },
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null) catch |err| return failed("creating the image", err);
    errdefer vkd.destroyImage(image, null);
    const allocation = try allocator.alloc(vkd.getImageMemoryRequirements(image), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindImageMemory(image, allocation.memory, allocation.offset) catch |err| return failed("binding its memory", err);
    const view = vkd.createImageView(&.{
        .image = image,
        .view_type = .@"2d",
        .format = format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = Swapchain.color_range,
    }, null) catch |err| return failed("creating its view", err);
    log.debug(.render, "render target {d}x{d}, {t}", .{ extent.width, extent.height, format });
    return .{ .image = image, .view = view, .allocation = allocation, .extent = extent, .format = format };
}

/// Frees the image, view, and memory. The GPU must be done with them.
pub fn deinit(target: *RenderTarget, context: *const Context, allocator: *GpuAllocator) void {
    const vkd = context.device.api();
    vkd.destroyImageView(target.view, null);
    vkd.destroyImage(target.image, null);
    allocator.free(target.allocation);
}

/// The best blit filter for drawing into a `format` target and blitting it
/// into a `format` swapchain image, or null when the device cannot blit it.
pub fn blitFilter(context: *const Context, format: vk.Format) ?vk.Filter {
    const features = context.instance.api().getPhysicalDeviceFormatProperties(context.gpu.handle, format).optimal_tiling_features;
    if (!(features.color_attachment and features.blit_src and features.blit_dst)) return null;
    return if (features.sampled_image_filter_linear) .linear else .nearest;
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "render target: {s} failed: {t}", .{ what, err });
    return error.RenderTargetCreateFailed;
}
