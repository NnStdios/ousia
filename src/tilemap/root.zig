//! Tilemap layer: a 2D world made of square tiles, and boxes moving in it.
//! Nothing here draws, so a server can use it; `scene2d` draws one.

/// A grid of tiles read from plain text.
pub const Tilemap = @import("Tilemap.zig");

test {
    _ = &Tilemap;
}
