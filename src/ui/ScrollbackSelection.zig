//! What is selected in a `Scrollback`, across its lines. Lines are named by
//! number, so the selection stays on its text as lines arrive and drop out.

const std = @import("std");
const Scrollback = @import("Scrollback.zig");
const LineEdit = @import("LineEdit.zig");
const text_units = @import("text_units.zig");

/// Plain data; starts with nothing selected.
pub const ScrollbackSelection = @This();

/// A place in the text, on a character boundary.
pub const Position = struct {
    /// The line's number (`Scrollback.dropped` + index).
    line: u64 = 0,
    /// In bytes.
    offset: usize = 0,

    fn before(a: Position, b: Position) bool {
        return if (a.line == b.line) a.offset < b.offset else a.line < b.line;
    }

    fn max(a: Position, b: Position) Position {
        return if (a.before(b)) b else a;
    }
};

const Span = struct {
    start: Position = .{},
    end: Position = .{},
};

selected: Span = .{},
/// What the last `press` selected, which a drag never lets go of.
pressed: Span = .{},
pressed_unit: LineEdit.Unit = .character,

/// Drops the selection and starts a new one at `position`, which must be in
/// a kept line: nothing yet, or the word there.
pub fn press(selection: *ScrollbackSelection, scrollback: *const Scrollback, position: Position, unit: LineEdit.Unit) void {
    selection.pressed_unit = unit;
    selection.pressed = selection.unitAt(scrollback, position);
    selection.selected = selection.pressed;
}

/// Selects from what was pressed to `position`, in a kept line, by whole
/// words after pressing a word.
pub fn drag(selection: *ScrollbackSelection, scrollback: *const Scrollback, position: Position) void {
    const reached = selection.unitAt(scrollback, position);
    const pressed = selection.pressed;
    selection.selected = if (reached.start.before(pressed.start))
        .{ .start = reached.start, .end = pressed.end }
    else
        .{ .start = pressed.start, .end = pressed.end.max(reached.end) };
}

pub fn selectAll(selection: *ScrollbackSelection, scrollback: *const Scrollback) void {
    if (scrollback.count == 0) return;
    const last = scrollback.get(scrollback.count - 1);
    selection.selected = .{
        .start = .{ .line = scrollback.dropped },
        .end = .{ .line = scrollback.dropped + scrollback.count - 1, .offset = last.text.len },
    };
}

pub fn clear(selection: *ScrollbackSelection) void {
    selection.* = .{};
}

/// Whether nothing is selected in the lines still kept.
pub fn isEmpty(selection: *const ScrollbackSelection, scrollback: *const Scrollback) bool {
    return !selection.selected.start.before(selection.selected.end) or selection.selected.end.line < scrollback.dropped;
}

/// The selected part of the `index`th kept line; empty when it has none.
pub fn inLine(selection: *const ScrollbackSelection, scrollback: *const Scrollback, index: usize) []const u8 {
    const number = scrollback.dropped + index;
    const text = scrollback.get(index).text;
    const start = selection.selected.start;
    const end = selection.selected.end;
    if (number < start.line or number > end.line) return text[0..0];
    return text[if (number == start.line) start.offset else 0..if (number == end.line) end.offset else text.len];
}

/// The selected text with a line break between lines; the caller frees it.
pub fn dupe(selection: *const ScrollbackSelection, scrollback: *const Scrollback, gpa: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    const start = @max(selection.selected.start.line, scrollback.dropped);
    for (0..scrollback.count) |i| {
        const number = scrollback.dropped + i;
        if (number < start or number > selection.selected.end.line) continue;
        if (number > start) try text.append(gpa, '\n');
        try text.appendSlice(gpa, selection.inLine(scrollback, i));
    }
    return text.toOwnedSlice(gpa);
}

fn unitAt(selection: *const ScrollbackSelection, scrollback: *const Scrollback, position: Position) Span {
    if (selection.pressed_unit == .character) return .{ .start = position, .end = position };
    const word = text_units.wordAt(scrollback.get(@intCast(position.line - scrollback.dropped)).text, position.offset);
    return .{
        .start = .{ .line = position.line, .offset = word.start },
        .end = .{ .line = position.line, .offset = word.end },
    };
}

const testing = std.testing;

fn expectSelected(selection: *const ScrollbackSelection, scrollback: *const Scrollback, expected: []const u8) !void {
    const text = try selection.dupe(scrollback, testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
    try testing.expectEqual(expected.len == 0, selection.isEmpty(scrollback));
}

test "a drag selects across lines either way, by whole words after a word" {
    var scrollback = try Scrollback.init(testing.allocator, 4);
    defer scrollback.deinit();
    for ([_][]const u8{ "one \u{3b1}\u{3b2}", "", "two three" }) |line| try scrollback.append(.output, line);
    var selection: ScrollbackSelection = .{};
    try expectSelected(&selection, &scrollback, "");
    selection.press(&scrollback, .{ .line = 2, .offset = 5 }, .character);
    try expectSelected(&selection, &scrollback, "");
    selection.drag(&scrollback, .{ .line = 0, .offset = 6 });
    try expectSelected(&selection, &scrollback, "\u{3b2}\n\ntwo t");
    selection.drag(&scrollback, .{ .line = 2, .offset = 9 });
    try expectSelected(&selection, &scrollback, "hree");

    selection.press(&scrollback, .{ .line = 2, .offset = 5 }, .word);
    try expectSelected(&selection, &scrollback, "three");
    selection.drag(&scrollback, .{ .line = 0, .offset = 6 });
    try expectSelected(&selection, &scrollback, "\u{3b1}\u{3b2}\n\ntwo three");
}

test "a selection stays on its text as lines arrive, and goes as its lines do" {
    var scrollback = try Scrollback.init(testing.allocator, 3);
    defer scrollback.deinit();
    for ([_][]const u8{ "a", "bb", "cc" }) |line| try scrollback.append(.output, line);
    var selection: ScrollbackSelection = .{};
    selection.press(&scrollback, .{ .line = 1, .offset = 1 }, .character);
    selection.drag(&scrollback, .{ .line = 2, .offset = 1 });
    try scrollback.append(.output, "d");
    try expectSelected(&selection, &scrollback, "b\nc");
    try scrollback.append(.output, "e");
    try expectSelected(&selection, &scrollback, "c");
    try scrollback.append(.output, "f");
    try expectSelected(&selection, &scrollback, "");

    selection.selectAll(&scrollback);
    try expectSelected(&selection, &scrollback, "d\ne\nf");
    scrollback.clear();
    try expectSelected(&selection, &scrollback, "");
    try scrollback.append(.output, "g");
    try expectSelected(&selection, &scrollback, "");
}
