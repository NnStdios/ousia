//! The size text takes when drawn with `text.draw`, without drawing it or
//! touching the renderer, so layout (Clay's measure callback) can call it.

const std = @import("std");
const core = @import("core");
const FontSet = @import("FontSet.zig");
const Shaper = @import("Shaper.zig");

const log = core.log;

/// Borrows the shaper (and through it the faces); owns nothing.
/// Main thread only.
pub const TextMeasure = @This();

/// A width and height in content pixels.
pub const Size = struct {
    width: f32,
    height: f32,
};

shaper: *Shaper,

/// The box `utf8` fills at `size` pixels with `face`: the widest line,
/// rounded up to a whole pixel, by the line count times the line height.
/// `\n` starts a line, so empty text is one empty line. Never fails: if
/// shaping or the face fails, the reason is logged and the line counts as empty.
pub fn measure(m: TextMeasure, face: FontSet.FaceId, size: u16, utf8: []const u8) Size {
    const started = m.shaper.probe.start();
    defer m.shaper.probe.stop(.text_measure, started);
    const line_height = @round((m.shaper.fonts.get(face).metrics(size) catch return .{ .width = 0, .height = 0 }).line_height);
    var width: f32 = 0;
    var line_count: f32 = 0;
    var lines = std.mem.splitScalar(u8, utf8, '\n');
    while (lines.next()) |line| {
        line_count += 1;
        width = @max(width, m.lineWidth(face, size, line));
    }
    return .{ .width = @ceil(width), .height = line_count * line_height };
}

/// `measure`'s height alone, which needs no shaping.
pub fn height(m: TextMeasure, face: FontSet.FaceId, size: u16, utf8: []const u8) f32 {
    const metrics = m.shaper.fonts.get(face).metrics(size) catch return 0;
    return @round(metrics.line_height) * @as(f32, @floatFromInt(std.mem.countScalar(u8, utf8, '\n') + 1));
}

fn lineWidth(m: TextMeasure, face: FontSet.FaceId, size: u16, line: []const u8) f32 {
    const glyphs = m.shaper.shape(face, size, line) catch |err| {
        log.err(.ui, "measuring text failed: {t}", .{err});
        return 0;
    };
    var pen: f32 = 0;
    for (glyphs) |glyph| pen += glyph.advance;
    return pen;
}

const testing = std.testing;
const FontFace = @import("FontFace.zig");
const bundled_font = @import("bundled_font").data;

const Fixture = struct {
    face: FontFace,
    fonts: FontSet,
    shaper: Shaper,
    id: FontSet.FaceId,

    fn init(fixture: *Fixture) !void {
        fixture.face = try .init(bundled_font, "bundled");
        errdefer fixture.face.deinit();
        fixture.fonts = .init(testing.allocator);
        errdefer fixture.fonts.deinit();
        fixture.id = try fixture.fonts.add(&fixture.face);
        fixture.shaper = try .init(testing.allocator, &fixture.fonts);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.shaper.deinit();
        fixture.fonts.deinit();
        fixture.face.deinit();
    }

    fn measure(fixture: *Fixture, utf8: []const u8) Size {
        const m: TextMeasure = .{ .shaper = &fixture.shaper };
        return m.measure(fixture.id, 20, utf8);
    }

    fn lineHeight(fixture: *Fixture) !f32 {
        return @round((try fixture.face.metrics(20)).line_height);
    }
};

test "a monospaced font measures each character one cell wide, ligatures included" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const cell = fixture.measure("a").width;
    try testing.expect(cell > 0);
    try testing.expectEqual(@ceil(cell * 3), fixture.measure("abc").width);
    try testing.expectEqual(fixture.measure("ab").width, fixture.measure("->").width);
    try testing.expectEqual(try fixture.lineHeight(), fixture.measure("abc").height);
}

test "empty text is one empty line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expectEqual(Size{ .width = 0, .height = try fixture.lineHeight() }, fixture.measure(""));
}

test "multi-line text is as wide as its widest line and one line height per line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const line_height = try fixture.lineHeight();
    try testing.expectEqual(Size{ .width = fixture.measure("abcd").width, .height = 2 * line_height }, fixture.measure("ab\nabcd"));
    try testing.expectEqual(Size{ .width = fixture.measure("ab").width, .height = 3 * line_height }, fixture.measure("ab\n\n"));
}

test "a glyph missing from every face still takes room" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const missing = 0x4e00;
    try testing.expectEqual(@as(?u32, null), fixture.face.glyphIndex(missing));
    try testing.expect(fixture.measure("a\u{4e00}b").width > fixture.measure("ab").width);
}
