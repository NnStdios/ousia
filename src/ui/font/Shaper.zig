//! Turns one line of UTF-8 into positioned glyphs with HarfBuzz, so
//! kerning, ligatures, and combining marks come out as the font intends.
//!
//! Fallback: each codepoint uses the first face that has it, trying the
//! requested face first and then the rest of the `FontSet` in order. A
//! codepoint no face has stays with the face before it and draws as that
//! font's missing-glyph box. Each run of codepoints on one face is shaped
//! on its own, with the whole line as context.

const std = @import("std");
const core = @import("core");
const hb = @import("harfbuzz");
const FontSet = @import("FontSet.zig");
const ShapeCache = @import("ShapeCache.zig");

const FaceId = FontSet.FaceId;

/// Owns a HarfBuzz buffer, its scratch lists, and a cache of shaped lines;
/// free with `deinit`.
/// Main thread only, like the faces it reads.
pub const Shaper = @This();

pub const Error = std.mem.Allocator.Error;

/// One glyph of a shaped line, in pixels, laid out left to right.
pub const Glyph = struct {
    face: FaceId,
    /// The glyph index in `face`, for `GlyphAtlas.glyph`.
    index: u32,
    /// Added to the pen position for this glyph only, +X right, +Y up.
    x_offset: f32,
    y_offset: f32,
    /// How far the pen moves after it.
    advance: f32,
};

gpa: std.mem.Allocator,
fonts: *const FontSet,
buffer: *hb.hb_buffer_t,
codepoints: std.ArrayList(hb.hb_codepoint_t) = .empty,
/// The face chosen for each entry of `codepoints`.
run_faces: std.ArrayList(FaceId) = .empty,
glyphs: std.ArrayList(Glyph) = .empty,
/// Shaping is the costliest part of drawing a UI frame, and most text is the same each frame.
cache: ShapeCache,
/// Where shaping time is reported; set after `init` to measure it.
probe: core.FrameProfile.Probe = .{},

/// A shaper for the faces in `fonts`, which must outlive it.
pub fn init(gpa: std.mem.Allocator, fonts: *const FontSet) Error!Shaper {
    const buffer = hb.hb_buffer_create() orelse return error.OutOfMemory;
    if (hb.hb_buffer_allocation_successful(buffer) == 0) {
        hb.hb_buffer_destroy(buffer);
        return error.OutOfMemory;
    }
    return .{ .gpa = gpa, .fonts = fonts, .buffer = buffer, .cache = .init(gpa) };
}

/// Frees the buffer and scratch lists.
pub fn deinit(shaper: *Shaper) void {
    hb.hb_buffer_destroy(shaper.buffer);
    shaper.codepoints.deinit(shaper.gpa);
    shaper.run_faces.deinit(shaper.gpa);
    shaper.glyphs.deinit(shaper.gpa);
    shaper.cache.deinit();
}

/// Starts a frame: cached lines unused for the whole last frame are
/// dropped. Call once per frame, before any text is measured or drawn.
pub fn beginFrame(shaper: *Shaper) void {
    shaper.cache.beginFrame();
}

/// Forgets every shaped line; call when a face is added or its font
/// changes, since fallback may now pick other faces.
pub fn fontsChanged(shaper: *Shaper) void {
    shaper.cache.clear();
}

/// Shapes `line` (no `\n`) at `size` pixels with `face` and its fallbacks.
/// Invalid UTF-8 shapes as U+FFFD. The result is valid until the second
/// `beginFrame` after this call.
pub fn shape(shaper: *Shaper, face: FaceId, size: u16, line: []const u8) Error![]const Glyph {
    if (try shaper.cache.get(face, size, line)) |glyphs| return glyphs;
    const started = shaper.probe.start();
    defer shaper.probe.stop(.text_shape, started);
    return shaper.cache.put(face, size, line, try shaper.shapeUncached(face, size, line));
}

fn shapeUncached(shaper: *Shaper, face: FaceId, size: u16, line: []const u8) Error![]const Glyph {
    shaper.codepoints.clearRetainingCapacity();
    shaper.glyphs.clearRetainingCapacity();
    var decoder: Codepoints = .{ .bytes = line };
    while (decoder.next()) |codepoint| try shaper.codepoints.append(shaper.gpa, codepoint);
    try shaper.run_faces.resize(shaper.gpa, shaper.codepoints.items.len);
    chooseFaces(shaper.codepoints.items, shaper.run_faces.items, face, shaper.fonts.count(), Coverage{ .fonts = shaper.fonts });

    var start: usize = 0;
    while (start < shaper.run_faces.items.len) {
        const run_face = shaper.run_faces.items[start];
        var end = start + 1;
        while (end < shaper.run_faces.items.len and shaper.run_faces.items[end] == run_face) end += 1;
        try shaper.shapeRun(run_face, size, start, end);
        start = end;
    }
    return shaper.glyphs.items;
}

fn shapeRun(shaper: *Shaper, face: FaceId, size: u16, start: usize, end: usize) Error!void {
    const buffer = shaper.buffer;
    hb.hb_buffer_clear_contents(buffer);
    const codepoints = shaper.codepoints.items;
    hb.hb_buffer_add_codepoints(buffer, codepoints.ptr, @intCast(codepoints.len), @intCast(start), @intCast(end - start));
    hb.hb_buffer_guess_segment_properties(buffer);
    const font = shaper.fonts.get(face).shaping;
    const scale: c_int = @as(c_int, size) * subpixels;
    hb.hb_font_set_scale(font, scale, scale);
    hb.hb_shape(font, buffer, null, 0);
    if (hb.hb_buffer_allocation_successful(buffer) == 0) return error.OutOfMemory;

    var count: c_uint = 0;
    const infos = hb.hb_buffer_get_glyph_infos(buffer, &count);
    const positions = hb.hb_buffer_get_glyph_positions(buffer, &count);
    try shaper.glyphs.ensureUnusedCapacity(shaper.gpa, count);
    for (infos[0..count], positions[0..count]) |info, position| {
        shaper.glyphs.appendAssumeCapacity(.{
            .face = face,
            .index = info.codepoint,
            .x_offset = fromSubpixels(position.x_offset),
            .y_offset = fromSubpixels(position.y_offset),
            .advance = fromSubpixels(position.x_advance),
        });
    }
}

/// Positions come back in 1/64 pixel, the same 26.6 fixed point FreeType uses.
const subpixels = 64;

fn fromSubpixels(value: hb.hb_position_t) f32 {
    return @as(f32, @floatFromInt(value)) / subpixels;
}

const Coverage = struct {
    fonts: *const FontSet,

    fn has(coverage: Coverage, face: FaceId, codepoint: u21) bool {
        return coverage.fonts.get(face).glyphIndex(codepoint) != null;
    }
};

/// Fills `faces[i]` with the face for `codepoints[i]` (see the file comment).
/// `coverage.has(face, codepoint)` says whether a face has a glyph.
fn chooseFaces(codepoints: []const hb.hb_codepoint_t, faces: []FaceId, primary: FaceId, face_count: u16, coverage: anytype) void {
    var previous = primary;
    for (codepoints, faces) |codepoint, *chosen| {
        chosen.* = firstCovering(@intCast(codepoint), primary, face_count, coverage) orelse previous;
        previous = chosen.*;
    }
}

fn firstCovering(codepoint: u21, primary: FaceId, face_count: u16, coverage: anytype) ?FaceId {
    if (coverage.has(primary, codepoint)) return primary;
    for (0..face_count) |i| {
        const face: FaceId = @fromBackingInt(@intCast(i));
        if (face != primary and coverage.has(face, codepoint)) return face;
    }
    return null;
}

/// Decodes UTF-8 one codepoint at a time, turning each invalid byte into U+FFFD.
const Codepoints = struct {
    bytes: []const u8,
    index: usize = 0,

    fn next(it: *Codepoints) ?u21 {
        if (it.index >= it.bytes.len) return null;
        const rest = it.bytes[it.index..];
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch return it.invalid();
        if (len > rest.len) return it.invalid();
        const codepoint = std.unicode.utf8Decode(rest[0..len]) catch return it.invalid();
        it.index += len;
        return codepoint;
    }

    fn invalid(it: *Codepoints) u21 {
        it.index += 1;
        return std.unicode.replacement_character;
    }
};

const testing = std.testing;

fn expectCodepoints(utf8: []const u8, expected: []const u21) !void {
    var it: Codepoints = .{ .bytes = utf8 };
    for (expected) |codepoint| try testing.expectEqual(@as(?u21, codepoint), it.next());
    try testing.expectEqual(@as(?u21, null), it.next());
}

test "codepoints decode UTF-8 and replace each invalid byte" {
    try expectCodepoints("a\u{e9}\u{1f600}", &.{ 'a', 0xe9, 0x1f600 });
    try expectCodepoints("", &.{});
    try expectCodepoints("\xffa", &.{ 0xfffd, 'a' });
    try expectCodepoints("a\xe2\x82", &.{ 'a', 0xfffd, 0xfffd });
    try expectCodepoints("\xc0\x80", &.{ 0xfffd, 0xfffd });
}

/// Face 0 has ASCII letters, face 1 has digits, face 2 has digits and '#'.
const TestCoverage = struct {
    fn has(_: TestCoverage, face: FaceId, codepoint: u21) bool {
        return switch (@backingInt(face)) {
            0 => std.ascii.isAlphabetic(@intCast(codepoint)),
            1 => std.ascii.isDigit(@intCast(codepoint)),
            2 => std.ascii.isDigit(@intCast(codepoint)) or codepoint == '#',
            else => false,
        };
    }
};

fn expectFaces(text: []const u8, primary: u16, expected: []const u16) !void {
    var codepoints: [16]hb.hb_codepoint_t = undefined;
    var faces: [16]FaceId = undefined;
    for (text, 0..) |char, i| codepoints[i] = char;
    chooseFaces(codepoints[0..text.len], faces[0..text.len], @fromBackingInt(primary), 3, TestCoverage{});
    for (expected, faces[0..text.len]) |want, got| try testing.expectEqual(want, @backingInt(got));
}

test "each codepoint falls back to the first face that has it, primary first" {
    try expectFaces("ab12#c", 0, &.{ 0, 0, 1, 1, 2, 0 });
    try expectFaces("12a", 2, &.{ 2, 2, 0 });
}

test "a codepoint no face has stays with the face before it" {
    try expectFaces("1?a?", 0, &.{ 1, 1, 0, 0 });
    try expectFaces("?a", 1, &.{ 1, 0 });
}
