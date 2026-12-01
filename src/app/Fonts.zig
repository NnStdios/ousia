//! The fonts text is drawn with: the bundled one at once, and the system's
//! default in front of it as soon as a background lookup finds it.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const ui = @import("ui");

/// Must not move after `init`, as its parts point at each other.
const Fonts = @This();

pub const Error = ui.FontFace.Error || ui.Shaper.Error;

system_lookup: ui.SystemFonts,
bundled_face: ui.FontFace,
system_face: ?ui.FontFace,
set: ui.FontSet,
/// The bundled font, which is monospaced.
bundled: ui.FontSet.FaceId,
glyphs: ui.GlyphAtlas,
shaper: ui.Shaper,

/// Loads the bundled font and starts looking for the system's. `gpa` must be
/// thread-safe and `io` usable from the lookup's thread.
pub fn init(fonts: *Fonts, gpa: std.mem.Allocator, io: std.Io) Error!void {
    fonts.system_lookup = .init(gpa, io);
    errdefer fonts.system_lookup.deinit();
    fonts.system_lookup.start() catch |err| core.log.warn(.app, "cannot start the system font lookup: {t}", .{err});
    fonts.system_face = null;
    fonts.bundled_face = try .init(ui.bundled_font, "bundled");
    errdefer fonts.bundled_face.deinit();
    fonts.set = .init(gpa);
    errdefer fonts.set.deinit();
    fonts.bundled = try fonts.set.add(&fonts.bundled_face);
    fonts.shaper = try .init(gpa, &fonts.set);
    fonts.glyphs = .init(gpa, &fonts.set);
}

/// Frees everything, the glyph textures in `gfx` included.
pub fn deinit(fonts: *Fonts, gfx: *renderer.Renderer) void {
    fonts.shaper.deinit();
    fonts.glyphs.deinit(gfx);
    fonts.set.deinit();
    if (fonts.system_face) |*face| face.deinit();
    fonts.bundled_face.deinit();
    fonts.system_lookup.deinit();
}

/// Makes `layout` draw with the system font once it is found. Call every frame.
pub fn update(fonts: *Fonts, layout: *ui.Ui) void {
    const found = fonts.system_lookup.poll() orelse return;
    if (fonts.addSystemFont(found)) |face| layout.face = face;
    layout.fontsChanged();
}

/// Text drawn with the returned face falls back to the bundled one; null (logged) on failure.
fn addSystemFont(fonts: *Fonts, found: ui.SystemFonts.Font) ?ui.FontSet.FaceId {
    fonts.system_face = ui.FontFace.initInCollection(found.bytes, found.index, found.path) catch return null;
    const face = fonts.set.add(&fonts.system_face.?) catch {
        core.log.err(.app, "out of memory adding the system font", .{});
        fonts.system_face.?.deinit();
        fonts.system_face = null;
        return null;
    };
    core.log.info(.app, "text now uses the system font {s}", .{found.path});
    return face;
}
