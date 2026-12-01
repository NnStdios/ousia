//! The depth image the 3D scene is tested against, one 32-bit float per
//! pixel with reverse depth (cleared to 0, nearer is greater). One image
//! serves every frame in flight: each frame clears it, and a barrier
//! orders that after the previous frame's depth tests.

const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const DrawList = @import("../DrawList.zig");

const log = core.log;

/// Owns the image, its view, and its memory; free with `deinit` once the
/// GPU is done with it. Main thread only.
pub const DepthBuffer = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{DepthBufferCreateFailed} || GpuAllocator.Error;

/// Every desktop GPU can render to it; float keeps reverse depth precise far away.
pub const format: vk.Format = .d32_sfloat;

/// What the depth buffer is cleared to: the farthest depth.
pub const clear_depth: f32 = 0;

/// Where the depth range is split between the layers: `DrawList.Layer.scene`
/// below it, `held` above. Half each costs the scene one bit of a float's
/// precision and leaves a held mesh far more than it needs.
const held_depth_min: f32 = 0.5;

/// `viewport` with its depth range narrowed to `layer`'s share, so every
/// pixel of a held mesh is nearer than any of the scene.
pub fn layerViewport(viewport: vk.Viewport, layer: DrawList.Layer) vk.Viewport {
    var narrowed = viewport;
    switch (layer) {
        .scene => narrowed.max_depth = held_depth_min,
        .held => narrowed.min_depth = held_depth_min,
    }
    return narrowed;
}

image: vk.Image,
view: vk.ImageView,
allocation: GpuAllocator.Allocation,
extent: vk.Extent2D,

/// A depth attachment of `extent` pixels.
pub fn init(context: *const Context, allocator: *GpuAllocator, extent: vk.Extent2D) Error!DepthBuffer {
    const vkd = context.device.api();
    const image = vkd.createImage(&.{
        .image_type = .@"2d",
        .format = format,
        .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
        .mip_levels = 1,
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        .usage = .{ .depth_stencil_attachment = true },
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
        .subresource_range = .{
            .aspect_mask = .{ .depth = true },
            .base_mip_level = 0,
            .level_count = 1,
            .base_array_layer = 0,
            .layer_count = 1,
        },
    }, null) catch |err| return failed("creating its view", err);
    log.debug(.render, "depth buffer {d}x{d}", .{ extent.width, extent.height });
    return .{ .image = image, .view = view, .allocation = allocation, .extent = extent };
}

/// Frees the image, view, and memory. The GPU must be done with them.
pub fn deinit(depth: *DepthBuffer, context: *const Context, allocator: *GpuAllocator) void {
    const vkd = context.device.api();
    vkd.destroyImageView(depth.view, null);
    vkd.destroyImage(depth.image, null);
    allocator.free(depth.allocation);
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "depth buffer: {s} failed: {t}", .{ what, err });
    return error.DepthBufferCreateFailed;
}
