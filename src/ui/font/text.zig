//! Draws UTF-8 text as shaped lines, adding one quad per glyph to a draw
//! list. Each glyph is its own quad with its own rectangle and colour, so
//! per-character effects can move or tint them later. `TextMeasure`
//! measures text the same way without drawing it.

const std = @import("std");
const renderer = @import("renderer");
const FontSet = @import("FontSet.zig");
const GlyphAtlas = @import("GlyphAtlas.zig");
const Shaper = @import("Shaper.zig");

const DrawList = renderer.DrawList;
const Renderer = renderer.Renderer;

/// Font sizes text accepts, in pixels; larger glyphs would not fit a page.
pub const max_size = 256;

/// How to draw a run of text.
pub const Style = struct {
    /// Tried first; codepoints it lacks fall back to the other faces (see `Shaper`).
    face: FontSet.FaceId,
    /// Pixel size, 1..`max_size`.
    size: u16,
    color: DrawList.Color,
};

/// Adds `utf8` to `list` with its first line's top-left at `origin`
/// (content pixels). `\n` starts a new line, spaced by the style face's
/// line height; invalid UTF-8 draws U+FFFD. Glyphs the atlas cannot fit
/// this frame are skipped (see `GlyphAtlas`).
pub fn draw(list: *DrawList, gfx: *Renderer, atlas: *GlyphAtlas, shaper: *Shaper, style: Style, utf8: []const u8, origin: [2]f32) GlyphAtlas.Error!void {
    std.debug.assert(style.size > 0 and style.size <= max_size);
    const metrics = shaper.fonts.get(style.face).metrics(style.size) catch return;
    var baseline = @round(origin[1] + metrics.ascent);
    var lines = std.mem.splitScalar(u8, utf8, '\n');
    while (lines.next()) |line| {
        var pen_x = origin[0];
        for (try shaper.shape(style.face, style.size, line)) |shaped| {
            defer pen_x += shaped.advance;
            const glyph = try atlas.glyph(gfx, shaped.face, style.size, shaped.index) orelse continue;
            const texture = glyph.texture orelse continue;
            const rect: DrawList.Rect = .{
                .x = @round(pen_x + shaped.x_offset) + @as(f32, @floatFromInt(glyph.left)),
                .y = baseline - @round(shaped.y_offset) - @as(f32, @floatFromInt(glyph.top)),
                .width = @floatFromInt(glyph.width),
                .height = @floatFromInt(glyph.height),
            };
            try list.texturedQuad(rect, texture, glyph.uv, style.color);
        }
        baseline += @round(metrics.line_height);
    }
}
