//! Shaped lines kept from frame to frame, so text that stays on screen is
//! shaped once instead of every frame. A line unused for a whole frame is
//! dropped, so the cache holds about what the last two frames showed.

const std = @import("std");
const FontSet = @import("FontSet.zig");
const Glyph = @import("Shaper.zig").Glyph;

/// Owns copies of every cached line and its glyphs; free with `deinit`.
/// Main thread only.
pub const ShapeCache = @This();

const Key = struct {
    face: FontSet.FaceId,
    size: u16,
    text: []const u8,
};

const KeyContext = struct {
    pub fn hash(_: KeyContext, key: Key) u64 {
        var hasher: std.hash.Wyhash = .init(0);
        hasher.update(std.mem.asBytes(&key.face));
        hasher.update(std.mem.asBytes(&key.size));
        hasher.update(key.text);
        return hasher.final();
    }

    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return a.face == b.face and a.size == b.size and std.mem.eql(u8, a.text, b.text);
    }
};

const Map = std.HashMapUnmanaged(Key, []const Glyph, KeyContext, std.hash_map.default_max_load_percentage);

/// Lines used this frame, with their memory.
const Generation = struct {
    map: Map = .empty,
    arena: std.heap.ArenaAllocator,

    fn reset(generation: *Generation) void {
        generation.map.clearRetainingCapacity();
        _ = generation.arena.reset(.retain_capacity);
    }
};

gpa: std.mem.Allocator,
current: Generation,
previous: Generation,

/// An empty cache that allocates from `gpa`.
pub fn init(gpa: std.mem.Allocator) ShapeCache {
    return .{
        .gpa = gpa,
        .current = .{ .arena = .init(gpa) },
        .previous = .{ .arena = .init(gpa) },
    };
}

/// Frees every cached line.
pub fn deinit(cache: *ShapeCache) void {
    cache.current.map.deinit(cache.gpa);
    cache.previous.map.deinit(cache.gpa);
    cache.current.arena.deinit();
    cache.previous.arena.deinit();
}

/// Starts a frame: lines not used since the last `beginFrame` are dropped,
/// which invalidates every slice `get` or `put` returned before the last one.
pub fn beginFrame(cache: *ShapeCache) void {
    std.mem.swap(Generation, &cache.current, &cache.previous);
    cache.current.reset();
}

/// Forgets every line, for when the fonts change.
pub fn clear(cache: *ShapeCache) void {
    cache.current.reset();
    cache.previous.reset();
}

/// The glyphs `text` was shaped into at `size` with `face`, or null when
/// it has not been shaped in this frame or the one before.
pub fn get(cache: *ShapeCache, face: FontSet.FaceId, size: u16, text: []const u8) std.mem.Allocator.Error!?[]const Glyph {
    const key: Key = .{ .face = face, .size = size, .text = text };
    if (cache.current.map.getContext(key, .{})) |glyphs| return glyphs;
    const glyphs = cache.previous.map.getContext(key, .{}) orelse return null;
    return try cache.put(face, size, text, glyphs);
}

/// Keeps a copy of `text` and its `glyphs` for this frame and the next;
/// returns the copy of `glyphs`.
pub fn put(cache: *ShapeCache, face: FontSet.FaceId, size: u16, text: []const u8, glyphs: []const Glyph) std.mem.Allocator.Error![]const Glyph {
    const arena = cache.current.arena.allocator();
    const key: Key = .{ .face = face, .size = size, .text = try arena.dupe(u8, text) };
    const copy = try arena.dupe(Glyph, glyphs);
    try cache.current.map.putContext(cache.gpa, key, copy, .{});
    return copy;
}

const testing = std.testing;

fn glyph(index: u32) Glyph {
    return .{ .face = @fromBackingInt(@intCast(0)), .index = index, .x_offset = 0, .y_offset = 0, .advance = 1 };
}

test "a line stays cached while it is used every frame and is dropped after a frame unused" {
    var cache: ShapeCache = .init(testing.allocator);
    defer cache.deinit();
    const face: FontSet.FaceId = @fromBackingInt(@intCast(0));
    _ = try cache.put(face, 20, "abc", &.{ glyph(1), glyph(2), glyph(3) });
    for (0..3) |_| {
        cache.beginFrame();
        const glyphs = (try cache.get(face, 20, "abc")).?;
        try testing.expectEqual(3, glyphs.len);
        try testing.expectEqual(2, glyphs[1].index);
    }
    cache.beginFrame();
    cache.beginFrame();
    try testing.expectEqual(null, try cache.get(face, 20, "abc"));
}

test "lines differing only in size or face are cached apart" {
    var cache: ShapeCache = .init(testing.allocator);
    defer cache.deinit();
    const face: FontSet.FaceId = @fromBackingInt(@intCast(0));
    _ = try cache.put(face, 20, "abc", &.{glyph(1)});
    try testing.expectEqual(null, try cache.get(face, 21, "abc"));
    try testing.expectEqual(null, try cache.get(@fromBackingInt(@intCast(1)), 20, "abc"));
    cache.clear();
    try testing.expectEqual(null, try cache.get(face, 20, "abc"));
}

test "the cache keeps its own copy of the text" {
    var cache: ShapeCache = .init(testing.allocator);
    defer cache.deinit();
    const face: FontSet.FaceId = @fromBackingInt(@intCast(0));
    var text = "abc".*;
    _ = try cache.put(face, 20, &text, &.{glyph(7)});
    text[0] = 'x';
    try testing.expectEqual(7, (try cache.get(face, 20, "abc")).?[0].index);
}
