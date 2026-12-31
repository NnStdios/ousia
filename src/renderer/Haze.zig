//! Haze in the open air, as in rain and snow: evenly thick below its top,
//! lit by the sky, and none under roofs, by a map of where the sky is
//! open (`Cover`). Drawn with the ground fogs.

const std = @import("std");
const Texture = @import("Texture.zig").Texture;

/// Plain data.
pub const Haze = @This();

/// Light lost per metre.
density: f32,
/// World height it goes up to, m.
top: f32,
/// Null for haze under roofs too.
cover: ?Cover = null,
/// The light baked round the view, which lights it in a scene without a sky.
baked_light: ?[3]f32 = null,

/// Where the air has nothing over it, by cells seen from above, at `slices`
/// heights. Outside of it all is open.
pub const Cover = struct {
    pub const slices = 8;

    /// The share of each cell that is open: at the four lower heights in the first texture's
    /// channels, and at the four upper ones in the second's. With all their mip levels, so that far
    /// cells do not flicker.
    textures: [2]Texture,
    /// World x and z of the first cell's outer corner, and the size of all of them, m.
    corner: [2]f32,
    size: [2]f32,
    /// Of one cell, m.
    cell_size: f32,
    /// World height of the lowest slice, and how far apart they are, m. Above the last nothing
    /// may be covered.
    bottom: f32,
    slice_height: f32,
};
