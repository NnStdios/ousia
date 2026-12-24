//! UI layer: Clay layout, fonts and text, the console, and HUD hosting.
//! Clay, FreeType, and HarfBuzz types never leave this layer.

const std = @import("std");
const zclay = @import("zclay");

/// One font file: glyph lookup, rasterising, and line metrics.
pub const FontFace = @import("font/FontFace.zig");
/// The faces text draws with, in fallback order.
pub const FontSet = @import("font/FontSet.zig");
/// Shapes lines of text into positioned glyphs.
pub const Shaper = @import("font/Shaper.zig");
/// Measures text as `text.draw` would lay it out.
pub const TextMeasure = @import("font/TextMeasure.zig");
/// Finds and reads the system's default font in the background.
pub const SystemFonts = @import("font/SystemFonts.zig");
/// Rasterised glyphs cached in GPU textures.
pub const GlyphAtlas = @import("font/GlyphAtlas.zig");
/// Draws strings into a draw list, one quad per glyph.
pub const text = @import("font/text.zig");
/// One Clay layout instance: per-frame input, layout, and drawing.
pub const Ui = @import("Ui.zig");

/// What a Clay custom element stands for, such as a backdrop effect.
pub const CustomElement = @import("CustomElement.zig").CustomElement;
/// Turns Clay render commands into draw-list quads.
pub const clay_render = @import("clay_render.zig");
/// Every colour, size, and timing the widgets use.
pub const Theme = @import("Theme.zig");

/// The colours the default theme is made of, and how to mix others.
pub const palette = @import("palette.zig");
/// Buttons, sliders, fields, drop-downs, tabs, and containers.
pub const widgets = @import("widgets.zig");
/// A scroll position eased towards its target.
pub const SmoothScroll = @import("SmoothScroll.zig");
/// Where the UI copies text to and pastes it from.
pub const Clipboard = @import("Clipboard.zig");
/// What a key press means to text and widgets.
pub const Key = @import("Key.zig").Key;
/// The drop-down developer console.
pub const Console = @import("Console.zig");
/// The font built into the engine (Maple Mono, SIL Open Font License 1.1),
/// used whenever no other font is loaded.
pub const bundled_font: []const u8 = @import("bundled_font").data;

test {
    _ = &FontFace;
    _ = &FontSet;
    _ = &Shaper;
    _ = &TextMeasure;
    _ = &GlyphAtlas;
    _ = &SystemFonts;
    _ = &text;
    _ = &Ui;
    _ = &clay_render;
    _ = &widgets;
    _ = &Console;
    _ = @import("ClipStack.zig");
    _ = @import("Completion.zig");
    _ = @import("ConsoleHistory.zig");
    _ = @import("LineEdit.zig");
    _ = @import("LogQueue.zig");
    _ = @import("Scrollback.zig");
    _ = @import("ScrollbackSelection.zig");
    _ = @import("TextSelection.zig");
    _ = @import("laid_out_text.zig");
    _ = @import("text_units.zig");
    _ = &SmoothScroll;
    _ = @import("font/ShelfPacker.zig");
}

test "zclay compiles on this Zig version" {
    @setEvalBranchQuota(100_000);
    std.testing.refAllDecls(zclay);
}

test "the bundled font loads and has the glyphs the engine relies on" {
    var face: FontFace = try .init(bundled_font, "bundled");
    defer face.deinit();
    for ("Aa0?") |char| try std.testing.expect(face.glyphIndex(char) != null);
    const metrics = try face.metrics(16);
    try std.testing.expect(metrics.ascent > 0 and metrics.descent > 0);
    try std.testing.expect(metrics.line_height > 0);
    const glyph = try face.render(face.glyphIndex('A').?, 16);
    try std.testing.expect(glyph.width > 0 and glyph.height > 0);
}
