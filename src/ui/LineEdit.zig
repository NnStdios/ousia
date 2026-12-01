//! A single line of editable UTF-8 text with a caret. The caret always
//! sits on a character boundary.

const std = @import("std");
const core = @import("core");

/// Plain data, no allocation.
pub const LineEdit = @This();

/// Longest line, in bytes; the console cannot run longer ones anyway.
pub const max_len = core.tokenizer.max_line_len;

buffer: [max_len]u8 = undefined,
len: usize = 0,
/// Byte offset of the caret.
caret: usize = 0,

/// The whole line.
pub fn text(edit: *const LineEdit) []const u8 {
    return edit.buffer[0..edit.len];
}

/// The text before the caret.
pub fn beforeCaret(edit: *const LineEdit) []const u8 {
    return edit.buffer[0..edit.caret];
}

/// The text after the caret.
pub fn afterCaret(edit: *const LineEdit) []const u8 {
    return edit.buffer[edit.caret..edit.len];
}

/// Replaces the line, cut to fit on a character boundary, with the caret
/// at the end.
pub fn set(edit: *LineEdit, utf8: []const u8) void {
    edit.len = fitLen(utf8, max_len);
    @memcpy(edit.buffer[0..edit.len], utf8[0..edit.len]);
    edit.caret = edit.len;
}

/// Empties the line.
pub fn clear(edit: *LineEdit) void {
    edit.len = 0;
    edit.caret = 0;
}

/// Inserts at the caret as much of `utf8` as fits, in whole characters,
/// and moves the caret past it.
pub fn insert(edit: *LineEdit, utf8: []const u8) void {
    const n = fitLen(utf8, max_len - edit.len);
    std.mem.copyBackwards(u8, edit.buffer[edit.caret + n .. edit.len + n], edit.buffer[edit.caret..edit.len]);
    @memcpy(edit.buffer[edit.caret..][0..n], utf8[0..n]);
    edit.len += n;
    edit.caret += n;
}

/// Deletes the character before the caret.
pub fn backspace(edit: *LineEdit) void {
    const start = edit.previousBoundary();
    edit.remove(start, edit.caret);
    edit.caret = start;
}

/// Deletes the character after the caret.
pub fn delete(edit: *LineEdit) void {
    edit.remove(edit.caret, edit.nextBoundary());
}

/// Moves the caret one character left.
pub fn left(edit: *LineEdit) void {
    edit.caret = edit.previousBoundary();
}

/// Moves the caret one character right.
pub fn right(edit: *LineEdit) void {
    edit.caret = edit.nextBoundary();
}

/// Moves the caret to the start.
pub fn home(edit: *LineEdit) void {
    edit.caret = 0;
}

/// Moves the caret to the end.
pub fn end(edit: *LineEdit) void {
    edit.caret = edit.len;
}

fn remove(edit: *LineEdit, start: usize, stop: usize) void {
    std.mem.copyForwards(u8, edit.buffer[start..], edit.buffer[stop..edit.len]);
    edit.len -= stop - start;
}

fn previousBoundary(edit: *const LineEdit) usize {
    var i = edit.caret;
    while (i > 0) {
        i -= 1;
        if (!isContinuationByte(edit.buffer[i])) break;
    }
    return i;
}

fn nextBoundary(edit: *const LineEdit) usize {
    var i = edit.caret;
    if (i == edit.len) return i;
    i += 1;
    while (i < edit.len and isContinuationByte(edit.buffer[i])) i += 1;
    return i;
}

/// The longest prefix of `utf8` within `max` bytes that ends on a character boundary.
fn fitLen(utf8: []const u8, max: usize) usize {
    if (utf8.len <= max) return utf8.len;
    var len = max;
    while (len > 0 and isContinuationByte(utf8[len])) len -= 1;
    return len;
}

fn isContinuationByte(byte: u8) bool {
    return byte & 0b1100_0000 == 0b1000_0000;
}

test "editing at the caret steps over whole multi-byte characters" {
    var edit: LineEdit = .{};
    edit.insert("a\u{20ac}b");
    edit.left();
    edit.left();
    try std.testing.expectEqualStrings("a", edit.beforeCaret());
    edit.insert("x");
    try std.testing.expectEqualStrings("ax\u{20ac}b", edit.text());
    edit.delete();
    try std.testing.expectEqualStrings("axb", edit.text());
    edit.end();
    edit.backspace();
    edit.backspace();
    try std.testing.expectEqualStrings("a", edit.text());
    edit.home();
    edit.backspace();
    edit.left();
    try std.testing.expectEqual(0, edit.caret);
    edit.end();
    edit.delete();
    edit.right();
    try std.testing.expectEqualStrings("a", edit.text());
    try std.testing.expectEqual(1, edit.caret);
}

test "input past the line limit is cut on a character boundary" {
    var edit: LineEdit = .{};
    const filler: [max_len - 2]u8 = @splat('a');
    edit.set(&filler);
    edit.insert("\u{20ac}");
    try std.testing.expectEqual(max_len - 2, edit.len);
    edit.insert("bcd");
    try std.testing.expectEqual(max_len, edit.len);
    try std.testing.expectEqualStrings("bc", edit.text()[max_len - 2 ..]);
}
