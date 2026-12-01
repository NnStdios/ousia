//! Scene2d layer: a 2D game's world on the renderer's quads, seen through a
//! camera: sprites, atlases, and tiles. World units are the game's choice;
//! +X right, +Y down.

/// Where the world is seen from.
pub const Camera2d = @import("Camera2d.zig");
/// Equal cells of one texture.
pub const Atlas = @import("Atlas.zig");
/// Part of a texture.
pub const Image = @import("Image.zig");
/// One image in the world.
pub const Sprite = @import("Sprite.zig");
/// Which cell of an atlas to show when.
pub const SpriteAnimation = @import("SpriteAnimation.zig");
/// Draws the part of a tilemap in view.
pub const drawTilemap = @import("draw_tilemap.zig").drawTilemap;

test {
    _ = &Camera2d;
    _ = &Atlas;
    _ = &Sprite;
    _ = &SpriteAnimation;
    _ = @import("draw_tilemap.zig");
}
