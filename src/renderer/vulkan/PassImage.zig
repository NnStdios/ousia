//! An image a pass keeps for itself, as big as what it draws into, which
//! shaders read through a descriptor slot of the pass's own.

const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Targets = @import("Targets.zig");

const log = core.log;

/// Free with `deinit` once the GPU is done with it. Main thread only.
pub const PassImage = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{TargetCreateFailed} || GpuAllocator.Error;

/// What to make.
pub const Desc = struct {
    extent: vk.Extent2D,
    format: vk.Format,
    levels: u32 = 1,
    usage: vk.ImageUsageFlags,
    aspect: vk.ImageAspectFlags = .{ .color = true },
    /// See `PassImage.slot`.
    slot: u32,
    /// Whose it is, for the log.
    pass: []const u8,
};

handle: vk.Image,
/// Of every level.
view: vk.ImageView,
allocation: GpuAllocator.Allocation,
/// Among its pass's descriptors, as `Textures` lays them out.
slot: u32,
/// Of every level.
state: Targets.State = .{},

/// Its descriptor is left for the pass to write.
pub fn init(context: *const Context, allocator: *GpuAllocator, desc: Desc) Error!PassImage {
    const vkd = context.device.api();
    const handle = vkd.createImage(&.{
        .image_type = .@"2d",
        .format = desc.format,
        .extent = .{ .width = desc.extent.width, .height = desc.extent.height, .depth = 1 },
        .mip_levels = desc.levels,
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        .usage = desc.usage,
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null) catch |err| return failed(desc.pass, "creating an image", err);
    errdefer vkd.destroyImage(handle, null);
    const allocation = try allocator.alloc(vkd.getImageMemoryRequirements(handle), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindImageMemory(handle, allocation.memory, allocation.offset) catch |err| return failed(desc.pass, "binding its memory", err);
    const view = vkd.createImageView(&.{
        .image = handle,
        .view_type = .@"2d",
        .format = desc.format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{ .aspect_mask = desc.aspect, .base_mip_level = 0, .level_count = desc.levels, .base_array_layer = 0, .layer_count = 1 },
    }, null) catch |err| return failed(desc.pass, "creating its view", err);
    return .{ .handle = handle, .view = view, .allocation = allocation, .slot = desc.slot };
}

/// Frees it. The GPU must be done with it.
pub fn deinit(image: *PassImage, context: *const Context, allocator: *GpuAllocator) void {
    const vkd = context.device.api();
    vkd.destroyImageView(image.view, null);
    vkd.destroyImage(image.handle, null);
    allocator.free(image.allocation);
}

fn failed(pass: []const u8, what: []const u8, err: anyerror) Error {
    log.err(.render, "{s}: {s} failed: {t}", .{ pass, what, err });
    return error.TargetCreateFailed;
}
