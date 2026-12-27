//! Images the headset shows from, which the renderer copies finished pictures
//! into (an OpenXR swapchain). The runtime makes them and lends one at a time.

const std = @import("std");
const xr = @import("openxr.zig");
const EyeView = @import("EyeView.zig");

const c = xr.c;

/// Free with `deinit`, once the GPU is done with every image. Main thread only.
pub const Pictures = @This();

pub const Error = error{
    /// The runtime takes no picture in the renderer's format.
    Unsupported,
} || xr.Error;

/// No runtime keeps more than three or four.
const images_max = 16;

instance: c.XrInstance,
handle: c.XrSwapchain,
size: EyeView.Size,
layers: u32,
/// `VkImage` handles.
images: [images_max]usize,
/// The one lent to us, from `borrow` until `giveBack`.
borrowed: ?u32 = null,
/// Whether one was ever given back, before which there is nothing to show.
has_picture: bool = false,

/// Images of `size` with `layers` layers each (an eye per layer). They hold
/// 8 bits a channel, sRGB-encoded, in the order red, green, blue, alpha.
pub fn init(instance: c.XrInstance, session: c.XrSession, size: EyeView.Size, layers: u32) Error!Pictures {
    try requireFormat(instance, session);
    var pictures: Pictures = .{ .instance = instance, .handle = null, .size = size, .layers = layers, .images = @splat(0) };
    try xr.check(instance, "creating the headset's images", c.xrCreateSwapchain(session, &c.XrSwapchainCreateInfo{
        .type = c.XR_TYPE_SWAPCHAIN_CREATE_INFO,
        .usageFlags = c.XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT | c.XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT | c.XR_SWAPCHAIN_USAGE_SAMPLED_BIT,
        .format = c.VK_FORMAT_R8G8B8A8_SRGB,
        .sampleCount = 1,
        .width = size.width,
        .height = size.height,
        .faceCount = 1,
        .arraySize = layers,
        .mipCount = 1,
    }, &pictures.handle));
    errdefer _ = c.xrDestroySwapchain(pictures.handle);

    var found: [images_max]c.XrSwapchainImageVulkan2KHR = @splat(.{ .type = c.XR_TYPE_SWAPCHAIN_IMAGE_VULKAN2_KHR });
    var count: u32 = 0;
    try xr.check(instance, "getting the headset's images", c.xrEnumerateSwapchainImages(pictures.handle, images_max, &count, @ptrCast(&found)));
    for (found[0..count], pictures.images[0..count]) |image, *handle| handle.* = @intFromPtr(image.image);
    return pictures;
}

/// Frees the images.
pub fn deinit(pictures: *Pictures) void {
    _ = c.xrDestroySwapchain(pictures.handle);
}

/// The `VkImage` to draw the next picture into, in the colour attachment
/// layout, ready once this returns. The same one until `giveBack`, so a frame
/// that did not come about loses nothing.
pub fn borrow(pictures: *Pictures) xr.Error!usize {
    if (pictures.borrowed) |index| return pictures.images[index];
    var index: u32 = 0;
    try xr.check(pictures.instance, "borrowing an image of the headset's", c.xrAcquireSwapchainImage(pictures.handle, null, &index));
    try xr.check(pictures.instance, "waiting for an image of the headset's", c.xrWaitSwapchainImage(pictures.handle, &c.XrSwapchainImageWaitInfo{
        .type = c.XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO,
        .timeout = c.XR_INFINITE_DURATION,
    }));
    pictures.borrowed = index;
    return pictures.images[index];
}

/// Shows the borrowed image from the next frame on. It must be back in the
/// colour attachment layout, and the commands drawing it already submitted.
pub fn giveBack(pictures: *Pictures) xr.Error!void {
    if (pictures.borrowed == null) return;
    pictures.borrowed = null;
    try xr.check(pictures.instance, "giving back an image of the headset's", c.xrReleaseSwapchainImage(pictures.handle, null));
    pictures.has_picture = true;
}

/// One layer of the last picture given back, whole, for a layer of a frame.
pub fn shown(pictures: *const Pictures, layer: u32) c.XrSwapchainSubImage {
    return .{
        .swapchain = pictures.handle,
        .imageRect = .{
            .offset = .{ .x = 0, .y = 0 },
            .extent = .{ .width = @intCast(pictures.size.width), .height = @intCast(pictures.size.height) },
        },
        .imageArrayIndex = layer,
    };
}

fn requireFormat(instance: c.XrInstance, session: c.XrSession) Error!void {
    var formats: [128]i64 = undefined;
    var count: u32 = 0;
    try xr.check(instance, "listing the headset's image formats", c.xrEnumerateSwapchainFormats(session, formats.len, &count, &formats));
    if (std.mem.indexOfScalar(i64, formats[0..count], c.VK_FORMAT_R8G8B8A8_SRGB) != null) return;
    @import("core").log.err(.vr, "the headset takes no pictures in R8G8B8A8_SRGB", .{});
    return error.Unsupported;
}
