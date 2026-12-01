//! Lines entered in the console, browsed with up and down. Leaving the
//! newest entry downwards brings back the line being typed before browsing.

const std = @import("std");
const core = @import("core");

/// Owns its entries; free with `deinit`. Main thread only.
pub const ConsoleHistory = @This();

/// Entries kept; older ones are forgotten.
pub const max_entries = 64;

gpa: std.mem.Allocator,
/// Oldest first.
entries: std.ArrayList([]const u8) = .empty,
/// The entry being shown, or null when not browsing.
browsing: ?usize = null,
draft_len: usize = 0,
draft_buffer: [core.tokenizer.max_line_len]u8 = undefined,

/// An empty history.
pub fn init(gpa: std.mem.Allocator) ConsoleHistory {
    return .{ .gpa = gpa };
}

/// Frees every entry.
pub fn deinit(history: *ConsoleHistory) void {
    for (history.entries.items) |entry| history.gpa.free(entry);
    history.entries.deinit(history.gpa);
}

/// Records an entered line and stops browsing. Blank lines and repeats of
/// the newest entry are not recorded.
pub fn add(history: *ConsoleHistory, line: []const u8) std.mem.Allocator.Error!void {
    history.browsing = null;
    if (std.mem.trim(u8, line, " \t").len == 0) return;
    const items = history.entries.items;
    if (items.len > 0 and std.mem.eql(u8, items[items.len - 1], line)) return;
    const owned = try history.gpa.dupe(u8, line);
    errdefer history.gpa.free(owned);
    if (items.len == max_entries) history.gpa.free(history.entries.orderedRemove(0));
    try history.entries.append(history.gpa, owned);
}

/// The entry before the shown one, starting from the newest; `current` is
/// the line being typed, kept as the draft when browsing starts. Null when
/// there is nothing older.
pub fn older(history: *ConsoleHistory, current: []const u8) ?[]const u8 {
    const items = history.entries.items;
    if (items.len == 0) return null;
    if (history.browsing) |shown| {
        if (shown == 0) return null;
        history.browsing = shown - 1;
    } else {
        history.draft_len = @min(current.len, history.draft_buffer.len);
        @memcpy(history.draft_buffer[0..history.draft_len], current[0..history.draft_len]);
        history.browsing = items.len - 1;
    }
    return items[history.browsing.?];
}

/// The entry after the shown one, or the draft once past the newest. Null
/// when not browsing.
pub fn newer(history: *ConsoleHistory) ?[]const u8 {
    const shown = history.browsing orelse return null;
    if (shown + 1 == history.entries.items.len) {
        history.browsing = null;
        return history.draft_buffer[0..history.draft_len];
    }
    history.browsing = shown + 1;
    return history.entries.items[shown + 1];
}

test "browsing walks back and forth and returns to the draft" {
    var history = ConsoleHistory.init(std.testing.allocator);
    defer history.deinit();
    try history.add("one");
    try history.add("two");
    try std.testing.expectEqualStrings("two", history.older("typing").?);
    try std.testing.expectEqualStrings("one", history.older("ignored").?);
    try std.testing.expectEqual(null, history.older("ignored"));
    try std.testing.expectEqualStrings("two", history.newer().?);
    try std.testing.expectEqualStrings("typing", history.newer().?);
    try std.testing.expectEqual(null, history.newer());
}

test "blank lines and repeats are not recorded" {
    var history = ConsoleHistory.init(std.testing.allocator);
    defer history.deinit();
    try history.add("a");
    try history.add("a");
    try history.add("  ");
    try history.add("b");
    try history.add("a");
    try std.testing.expectEqual(3, history.entries.items.len);
}

test "only the newest entries are kept, and adding stops browsing" {
    var history = ConsoleHistory.init(std.testing.allocator);
    defer history.deinit();
    var buf: [8]u8 = undefined;
    for (0..max_entries + 5) |i| try history.add(try std.fmt.bufPrint(&buf, "{d}", .{i}));
    try std.testing.expectEqual(max_entries, history.entries.items.len);
    try std.testing.expectEqualStrings("5", history.entries.items[0]);
    _ = history.older("");
    try history.add("new");
    try std.testing.expectEqualStrings("new", history.older("").?);
}
