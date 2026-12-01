//! A line of text cut to the box it is laid out in, drawn by `clay_render`
//! from a Clay custom element. Clay clip elements would do the same, but
//! Clay keeps room for only 10 of them a frame, so they are left to scroll areas.

const renderer = @import("renderer");
const FontSet = @import("font/FontSet.zig");

/// Plain data, in `Ui`'s frame memory until the next `begin`.
pub const ClippedText = @This();

/// UTF-8; must stay valid until `Ui.end`.
text: []const u8,
face: FontSet.FaceId,
/// In pixels.
size: u16,
color: renderer.DrawList.Color,
/// How far the text is slid left within its box, in pixels.
offset: f32 = 0,
