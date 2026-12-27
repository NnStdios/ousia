//! An image the renderer copies a finished picture into but does not own,
//! such as one a headset shows from; see `Frame.show`.

const scaling = @import("scaling.zig");

/// Plain data. It must be 8-bit RGBA in sRGB, made on the renderer's device
/// (see `VulkanHost`), and take transfers.
pub const HostImage = @This();

/// A `VkImage`, which must live until the GPU has finished the frame.
handle: usize,
layer: u32 = 0,
size: scaling.Size,
