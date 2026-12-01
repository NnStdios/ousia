//! One texture holding images of one size in a grid, such as the frames of
//! an animation or a set of tiles. Drawn at less than full size, the images
//! mix with their neighbours unless there is room between them.

const std = @import("std");
const renderer = @import("renderer");
const Rect = renderer.DrawList.Rect;
const Filter = renderer.DrawList.Quad.Filter;
const Image = @import("Image.zig");

/// Plain data; does not own the texture.
pub const Atlas = @This();

texture: renderer.Texture,
/// The texture's size, in its own pixels.
width: u32,
height: u32,
cell_width: u32,
cell_height: u32,
/// Pixels around the grid, and between neighbouring cells.
margin: u32 = 0,
spacing: u32 = 0,
filter: Filter = .linear,

/// Cells in a row.
pub fn columns(atlas: Atlas) u32 {
    return count(atlas.width, atlas.margin, atlas.cell_width, atlas.spacing);
}

/// Every cell there is.
pub fn cellCount(atlas: Atlas) u32 {
    return atlas.columns() * count(atlas.height, atlas.margin, atlas.cell_height, atlas.spacing);
}

/// How many cells fit along one side.
fn count(side: u32, margin: u32, cell: u32, spacing: u32) u32 {
    const usable = side -| 2 * margin;
    if (usable < cell) return 0;
    return (usable - cell) / (cell + spacing) + 1;
}

/// The image in `cell`, which counts along the top row and then the rows below.
pub fn image(atlas: Atlas, cell: u32) Image {
    std.debug.assert(cell < atlas.cellCount());
    const column = cell % atlas.columns();
    const row = cell / atlas.columns();
    const x = atlas.margin + column * (atlas.cell_width + atlas.spacing);
    const y = atlas.margin + row * (atlas.cell_height + atlas.spacing);
    const inset = atlas.insetPixels();
    return .{
        .texture = atlas.texture,
        .uv = .{
            .x = fraction(x, inset, atlas.width),
            .y = fraction(y, inset, atlas.height),
            .width = fraction(atlas.cell_width, -2 * inset, atlas.width),
            .height = fraction(atlas.cell_height, -2 * inset, atlas.height),
        },
        .filter = atlas.filter,
    };
}

/// How far inside its cell an image is read, so a neighbour never shows at
/// its edge: smooth filtering mixes pixels up to half a pixel apart, and
/// nearest only has to allow for rounding.
fn insetPixels(atlas: Atlas) f32 {
    return switch (atlas.filter) {
        .linear => 0.5,
        .nearest => 1.0 / 64.0,
    };
}

fn fraction(pixels: u32, offset: f32, side: u32) f32 {
    return (@as(f32, @floatFromInt(pixels)) + offset) / @as(f32, @floatFromInt(side));
}

const testing = std.testing;
const test_texture: renderer.Texture = .{ .handle = .{ .id = 1 } };

test "cells count along rows, around margins and spacing" {
    const atlas: Atlas = .{ .texture = test_texture, .width = 53, .height = 36, .cell_width = 16, .cell_height = 16, .margin = 1, .spacing = 1, .filter = .nearest };
    try testing.expectEqual(3, atlas.columns());
    try testing.expectEqual(6, atlas.cellCount());
    const uv = atlas.image(4).uv;
    try testing.expectApproxEqAbs(18.0 / 53.0, uv.x, 1e-3);
    try testing.expectApproxEqAbs(18.0 / 36.0, uv.y, 1e-3);
}

test "a smooth image is read half a pixel inside its cell" {
    const atlas: Atlas = .{ .texture = test_texture, .width = 32, .height = 16, .cell_width = 16, .cell_height = 16 };
    try testing.expectEqual(Rect{ .x = 16.5 / 32.0, .y = 0.5 / 16.0, .width = 15.0 / 32.0, .height = 15.0 / 16.0 }, atlas.image(1).uv);
}

test "a texture smaller than a cell has no cells" {
    const atlas: Atlas = .{ .texture = test_texture, .width = 8, .height = 64, .cell_width = 16, .cell_height = 16 };
    try testing.expectEqual(0, atlas.cellCount());
}
