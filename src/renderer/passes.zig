//! Passes built from nothing but `Frame`'s own, so a game can copy any of
//! them and change it.

const DrawList = @import("DrawList.zig");
const Frame = @import("Frame.zig");

/// What a frame is when the game adds no passes of its own: `list`'s 3D
/// scene, if it has a camera, and its 2D over it.
pub fn standard(frame: *Frame, list: *const DrawList) Frame.Error!void {
    frame.clear_color = list.dimmedClearColor();
    if (list.camera != null) try frame.scene(.{ .list = list, .color = .screen });
    try frame.quads(.{ .list = list, .into = .screen });
}
