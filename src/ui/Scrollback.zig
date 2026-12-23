//! The console's recent lines, oldest first, dropping the oldest when full.

const std = @import("std");

/// Owns every line's text; free with `deinit`. Main thread only.
pub const Scrollback = @This();

/// What a line is, which picks its colour.
pub const Kind = enum { input, output, debug, info, warn, err };

/// One line; `text` is owned by the scrollback.
pub const Line = struct {
    kind: Kind,
    text: []const u8,
};

gpa: std.mem.Allocator,
/// A ring: `count` lines starting at `start`.
lines: []Line,
start: usize = 0,
count: usize = 0,
/// Lines dropped or cleared so far, which numbers the oldest kept line.
/// Unlike its index, a line's number (`dropped` + index) never changes.
dropped: u64 = 0,

/// An empty scrollback keeping the last `capacity` lines.
pub fn init(gpa: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!Scrollback {
    std.debug.assert(capacity > 0);
    return .{ .gpa = gpa, .lines = try gpa.alloc(Line, capacity) };
}

/// Frees every line.
pub fn deinit(scrollback: *Scrollback) void {
    scrollback.clear();
    scrollback.gpa.free(scrollback.lines);
}

/// Adds a copy of `text` as the newest line.
pub fn append(scrollback: *Scrollback, kind: Kind, text: []const u8) std.mem.Allocator.Error!void {
    const owned = try scrollback.gpa.dupe(u8, text);
    const capacity = scrollback.lines.len;
    if (scrollback.count == capacity) {
        scrollback.gpa.free(scrollback.lines[scrollback.start].text);
        scrollback.start = (scrollback.start + 1) % capacity;
        scrollback.count -= 1;
        scrollback.dropped += 1;
    }
    scrollback.lines[(scrollback.start + scrollback.count) % capacity] = .{ .kind = kind, .text = owned };
    scrollback.count += 1;
}

/// Frees every line, keeping the capacity.
pub fn clear(scrollback: *Scrollback) void {
    for (0..scrollback.count) |i| scrollback.gpa.free(scrollback.get(i).text);
    scrollback.start = 0;
    scrollback.dropped += scrollback.count;
    scrollback.count = 0;
}

/// The `index`th line, 0 being the oldest kept.
pub fn get(scrollback: *const Scrollback, index: usize) Line {
    std.debug.assert(index < scrollback.count);
    return scrollback.lines[(scrollback.start + index) % scrollback.lines.len];
}

/// Where `text`, a slice of a kept line, is: the line's number (`dropped`
/// + index) and the byte offset in it. Null when it is from elsewhere.
pub fn find(scrollback: *const Scrollback, text: []const u8) ?struct { line: u64, offset: usize } {
    const address = @intFromPtr(text.ptr);
    for (0..scrollback.count) |i| {
        const line = scrollback.get(i).text;
        const start = @intFromPtr(line.ptr);
        if (address >= start and address + text.len <= start + line.len) return .{ .line = scrollback.dropped + i, .offset = address - start };
    }
    return null;
}

test "a full scrollback drops its oldest lines" {
    var scrollback = try Scrollback.init(std.testing.allocator, 3);
    defer scrollback.deinit();
    for ([_][]const u8{ "a", "b", "c", "d", "e" }) |text| try scrollback.append(.output, text);
    try std.testing.expectEqual(3, scrollback.count);
    try std.testing.expectEqualStrings("c", scrollback.get(0).text);
    try std.testing.expectEqualStrings("e", scrollback.get(2).text);
}

test "a cleared scrollback fills again from the start" {
    var scrollback = try Scrollback.init(std.testing.allocator, 2);
    defer scrollback.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |text| try scrollback.append(.output, text);
    scrollback.clear();
    try std.testing.expectEqual(0, scrollback.count);
    try scrollback.append(.output, "d");
    try std.testing.expectEqualStrings("d", scrollback.get(0).text);
}
