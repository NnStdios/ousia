//! One font file, opened twice from the same bytes: FreeType rasterises
//! glyphs and reports line metrics, HarfBuzz reads it for shaping. Glyphs
//! are addressed by the font's own glyph index, which is what shaping produces.

const std = @import("std");
const core = @import("core");
const ft = @import("freetype");
const hb = @import("harfbuzz");

const log = core.log;

/// Owns its own FreeType library, so faces on different threads never
/// share one, and its HarfBuzz font; free with `deinit`. One thread at a time.
pub const FontFace = @This();

/// Load or rasterise failures; the reason is logged before returning.
pub const Error = error{ FontLoadFailed, GlyphFailed };

/// Line metrics at one pixel size, in pixels.
pub const Metrics = struct {
    /// From the baseline up to the top of the tallest glyphs.
    ascent: f32,
    /// From the baseline down to the bottom of the lowest glyphs (positive).
    descent: f32,
    /// Baseline to baseline.
    line_height: f32,
};

/// One rasterised glyph at one pixel size.
pub const Glyph = struct {
    width: u32,
    height: u32,
    /// Coverage bytes, `height` rows of `width`, each `pitch` bytes apart.
    /// Valid until the next `render` on this face.
    pixels: []const u8,
    pitch: u32,
    /// From the pen position to the bitmap's left edge, +X right.
    left: i32,
    /// From the baseline up to the bitmap's top edge.
    top: i32,
};

library: ft.FT_Library,
face: ft.FT_Face,
/// The same font for HarfBuzz, with its own OpenType loader.
shaping: *hb.hb_font_t,
/// The pixel size last set on `face`, so a run at one size sets it once.
size: u32 = 0,

/// Opens the font in `bytes` (TrueType, OpenType, ...). `bytes` must
/// outlive the face; FreeType reads glyphs from it on demand.
pub fn init(bytes: []const u8, name: []const u8) Error!FontFace {
    return initInCollection(bytes, 0, name);
}

/// Like `init`, for face `index` of a collection (`.ttc`); 0 for single fonts.
pub fn initInCollection(bytes: []const u8, index: u32, name: []const u8) Error!FontFace {
    var library: ft.FT_Library = null;
    if (ft.FT_Init_FreeType(&library) != 0) return loadFailed(name, "starting FreeType");
    errdefer _ = ft.FT_Done_FreeType(library);
    var face: ft.FT_Face = null;
    if (ft.FT_New_Memory_Face(library, bytes.ptr, @intCast(bytes.len), @intCast(index), &face) != 0) return loadFailed(name, "reading the font");
    errdefer _ = ft.FT_Done_Face(face);
    const shaping = try shapingFont(bytes, index, name);
    log.debug(.ui, "font {s}: {s} {s}, {d} glyphs", .{ name, std.mem.span(face.*.family_name), std.mem.span(face.*.style_name), face.*.num_glyphs });
    return .{ .library = library, .face = face, .shaping = shaping };
}

/// Closes the face, its FreeType library, and its HarfBuzz font.
pub fn deinit(face: *FontFace) void {
    hb.hb_font_destroy(face.shaping);
    _ = ft.FT_Done_Face(face.face);
    _ = ft.FT_Done_FreeType(face.library);
}

/// The glyph for `codepoint`, or null when the font has none.
pub fn glyphIndex(face: *const FontFace, codepoint: u21) ?u32 {
    var glyph: hb.hb_codepoint_t = 0;
    if (hb.hb_font_get_nominal_glyph(face.shaping, codepoint, &glyph) == 0) return null;
    return glyph;
}

/// Line metrics at `size` pixels.
pub fn metrics(face: *FontFace, size: u32) Error!Metrics {
    try face.setSize(size);
    const m = face.face.*.size.*.metrics;
    return .{
        .ascent = fromFixed(m.ascender),
        .descent = -fromFixed(m.descender),
        .line_height = fromFixed(m.height),
    };
}

/// Rasterises `glyph_index` at `size` pixels into 8-bit coverage.
pub fn render(face: *FontFace, glyph_index: u32, size: u32) Error!Glyph {
    try face.setSize(size);
    if (ft.FT_Load_Glyph(face.face, glyph_index, ft.FT_LOAD_RENDER) != 0) return glyphFailed(glyph_index, "loading");
    const slot = face.face.*.glyph;
    const bitmap = slot.*.bitmap;
    if (bitmap.rows != 0 and (bitmap.pixel_mode != ft.FT_PIXEL_MODE_GRAY or bitmap.pitch < 0)) return glyphFailed(glyph_index, "rendering to coverage");
    const pitch: u32 = @intCast(bitmap.pitch);
    return .{
        .width = bitmap.width,
        .height = bitmap.rows,
        .pixels = if (bitmap.rows == 0) &.{} else bitmap.buffer[0 .. pitch * bitmap.rows],
        .pitch = pitch,
        .left = slot.*.bitmap_left,
        .top = slot.*.bitmap_top,
    };
}

/// A HarfBuzz font over `bytes`; the blob borrows them, it does not copy.
fn shapingFont(bytes: []const u8, index: u32, name: []const u8) Error!*hb.hb_font_t {
    const blob = hb.hb_blob_create(bytes.ptr, @intCast(bytes.len), hb.HB_MEMORY_MODE_READONLY, null, null);
    defer hb.hb_blob_destroy(blob);
    const hb_face = hb.hb_face_create(blob, index);
    defer hb.hb_face_destroy(hb_face);
    // HarfBuzz returns its shared empty font instead of null when it fails.
    const font = hb.hb_font_create(hb_face) orelse return loadFailed(name, "opening the font for shaping");
    if (hb.hb_face_get_glyph_count(hb_face) == 0) {
        hb.hb_font_destroy(font);
        return loadFailed(name, "opening the font for shaping");
    }
    return font;
}

fn setSize(face: *FontFace, size: u32) Error!void {
    if (face.size == size) return;
    if (ft.FT_Set_Pixel_Sizes(face.face, 0, size) != 0) {
        log.err(.ui, "font size {d} px is not available", .{size});
        return error.GlyphFailed;
    }
    face.size = size;
}

/// FreeType's 26.6 fixed point (1/64 pixel) to pixels.
fn fromFixed(value: ft.FT_Pos) f32 {
    return @as(f32, @floatFromInt(value)) / 64;
}

fn loadFailed(name: []const u8, what: []const u8) Error {
    log.err(.ui, "font {s}: {s} failed", .{ name, what });
    return error.FontLoadFailed;
}

fn glyphFailed(glyph_index: u32, what: []const u8) Error {
    log.err(.ui, "glyph {d}: {s} failed", .{ glyph_index, what });
    return error.GlyphFailed;
}
