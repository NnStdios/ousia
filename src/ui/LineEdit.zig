//! A single line of editable UTF-8 text with a caret, a selection, and how
//! far it is scrolled in a box too narrow for it. The caret and the
//! selection's ends always sit on character boundaries.

const std = @import("std");
const core = @import("core");
const Clipboard = @import("Clipboard.zig");
const Key = @import("Key.zig").Key;
const text_units = @import("text_units.zig");

const Range = text_units.Range;

/// Plain data, no allocation.
pub const LineEdit = @This();

/// Longest line, in bytes; the console cannot run longer ones anyway.
pub const max_len = core.tokenizer.max_line_len;

/// What a press selects and a drag then extends by.
pub const Unit = enum { character, word };

buffer: [max_len]u8 = undefined,
len: usize = 0,
/// Byte offset of the caret, the end of the selection that moves.
caret: usize = 0,
/// The selection's other end; equal to `caret` when nothing is selected.
anchor: usize = 0,
/// Pixels hidden left of the box the line shows in.
scroll: f32 = 0,
/// What the last `press` selected, which a drag never lets go of; null once
/// the text has changed, which ends the drag.
pressed: ?Range = null,
pressed_unit: Unit = .character,

/// The whole line.
pub fn text(edit: *const LineEdit) []const u8 {
    return edit.buffer[0..edit.len];
}

/// The text before the caret.
pub fn beforeCaret(edit: *const LineEdit) []const u8 {
    return edit.buffer[0..edit.caret];
}

/// The selected bytes; empty when nothing is selected.
pub fn selection(edit: *const LineEdit) Range {
    return .{ .start = @min(edit.anchor, edit.caret), .end = @max(edit.anchor, edit.caret) };
}

pub fn selectedText(edit: *const LineEdit) []const u8 {
    const range = edit.selection();
    return edit.buffer[range.start..range.end];
}

/// Selects nothing, leaving the caret.
pub fn dropSelection(edit: *LineEdit) void {
    edit.moveTo(edit.caret);
}

/// Replaces the line, cut to fit on a character boundary, with the caret
/// at the end and nothing selected.
pub fn set(edit: *LineEdit, utf8: []const u8) void {
    edit.clear();
    edit.len = text_units.fitLen(utf8, max_len);
    @memcpy(edit.buffer[0..edit.len], utf8[0..edit.len]);
    edit.moveTo(edit.len);
}

/// Empties the line.
pub fn clear(edit: *LineEdit) void {
    edit.len = 0;
    edit.scroll = 0;
    edit.pressed = null;
    edit.moveTo(0);
}

/// Replaces the selection with as much of `utf8` as fits, in whole
/// characters, and moves the caret past it. Being one line, it takes line
/// breaks as a space, none at the end, and drops other control characters.
pub fn insert(edit: *LineEdit, utf8: []const u8) void {
    if (utf8.len == 0) return;
    edit.deleteSelection();
    var clean: [max_len]u8 = undefined;
    const added = singleLine(std.mem.trimEnd(u8, utf8, "\r\n"), clean[0 .. max_len - edit.len]);
    std.mem.copyBackwards(u8, edit.buffer[edit.caret + added.len .. edit.len + added.len], edit.buffer[edit.caret..edit.len]);
    @memcpy(edit.buffer[edit.caret..][0..added.len], added);
    edit.len += added.len;
    edit.moveTo(edit.caret + added.len);
}

/// Edits, moves, selects, copies, or pastes as `key` says; false when it
/// is not a key for editing text.
pub fn handleKey(edit: *LineEdit, key: Key, clipboard: Clipboard) bool {
    if (edit.handleSelectionKey(key, clipboard)) return true;
    const line = edit.text();
    const selected = edit.selection();
    const has_selection = selected.start != selected.end;
    switch (key) {
        .backspace => {
            if (!has_selection) edit.anchor = text_units.previousCharacter(line, edit.caret);
            edit.deleteSelection();
        },
        .delete => {
            if (!has_selection) edit.anchor = text_units.nextCharacter(line, edit.caret);
            edit.deleteSelection();
        },
        .left => edit.moveTo(if (has_selection) selected.start else text_units.previousCharacter(line, edit.caret)),
        .right => edit.moveTo(if (has_selection) selected.end else text_units.nextCharacter(line, edit.caret)),
        .word_left => edit.moveTo(text_units.previousWord(line, edit.caret)),
        .word_right => edit.moveTo(text_units.nextWord(line, edit.caret)),
        .home => edit.moveTo(0),
        .end => edit.moveTo(edit.len),
        .cut => if (has_selection and clipboard.write(edit.selectedText())) edit.deleteSelection(),
        .paste => {
            var buffer: [max_len]u8 = undefined;
            edit.insert(clipboard.read(&buffer));
        },
        else => return false,
    }
    return true;
}

/// Selects or copies as `key` says; false for a key that would do more,
/// so text that cannot be edited can use it too.
pub fn handleSelectionKey(edit: *LineEdit, key: Key, clipboard: Clipboard) bool {
    const line = edit.text();
    switch (key) {
        .select_left => edit.caret = text_units.previousCharacter(line, edit.caret),
        .select_right => edit.caret = text_units.nextCharacter(line, edit.caret),
        .select_word_left => edit.caret = text_units.previousWord(line, edit.caret),
        .select_word_right => edit.caret = text_units.nextWord(line, edit.caret),
        .select_home => edit.caret = 0,
        .select_end => edit.caret = edit.len,
        .select_all => {
            edit.anchor = 0;
            edit.caret = edit.len;
        },
        .copy => if (edit.anchor != edit.caret) {
            _ = clipboard.write(edit.selectedText());
        },
        else => return false,
    }
    return true;
}

/// Puts the caret at `offset`, or selects the word there. `offset` must be
/// a character boundary.
pub fn press(edit: *LineEdit, offset: usize, unit: Unit) void {
    edit.pressed_unit = unit;
    const pressed = edit.unitAt(offset);
    edit.pressed = pressed;
    edit.anchor = pressed.start;
    edit.caret = pressed.end;
}

/// Selects from what was pressed to `offset`, by whole words after
/// pressing a word; nothing once an edit followed the press. `offset` must
/// be a character boundary.
pub fn drag(edit: *LineEdit, offset: usize) void {
    const pressed = edit.pressed orelse return;
    const reached = edit.unitAt(offset);
    const backwards = reached.start < pressed.start;
    edit.anchor = if (backwards) pressed.end else pressed.start;
    edit.caret = if (backwards) reached.start else @max(reached.end, pressed.end);
}

/// Scrolls just enough to show the caret, which is `caret_x` pixels into a
/// line `text_width` wide, in `room` pixels; a line that fits is not scrolled.
pub fn scrollToCaret(edit: *LineEdit, caret_x: f32, text_width: f32, room: f32) void {
    const shown = @max(room, 0);
    edit.scroll = std.math.clamp(edit.scroll, caret_x - shown, caret_x);
    edit.scroll = std.math.clamp(edit.scroll, 0, @max(text_width - shown, 0));
}

fn unitAt(edit: *const LineEdit, offset: usize) Range {
    return switch (edit.pressed_unit) {
        .character => .{ .start = offset, .end = offset },
        .word => text_units.wordAt(edit.text(), offset),
    };
}

fn moveTo(edit: *LineEdit, offset: usize) void {
    edit.caret = offset;
    edit.anchor = offset;
}

fn deleteSelection(edit: *LineEdit) void {
    edit.pressed = null;
    const range = edit.selection();
    std.mem.copyForwards(u8, edit.buffer[range.start..], edit.buffer[range.end..edit.len]);
    edit.len -= range.end - range.start;
    edit.moveTo(range.start);
}

/// `utf8` as one line in `out`, stopping before the first character that does not fit.
fn singleLine(utf8: []const u8, out: []u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < utf8.len) {
        const start = i;
        i = text_units.nextCharacter(utf8, i);
        const character = switch (utf8[start]) {
            '\r', '\n' => blk: {
                while (i < utf8.len and (utf8[i] == '\r' or utf8[i] == '\n')) i += 1;
                break :blk " ";
            },
            '\t' => " ",
            else => |byte| if (std.ascii.isControl(byte)) continue else utf8[start..i],
        };
        if (len + character.len > out.len) break;
        @memcpy(out[len..][0..character.len], character);
        len += character.len;
    }
    return out[0..len];
}

const testing = std.testing;

fn expectLine(edit: *const LineEdit, expected: []const u8, selected: []const u8) !void {
    try testing.expectEqualStrings(expected, edit.text());
    try testing.expectEqualStrings(selected, edit.selectedText());
}

fn pressKeys(edit: *LineEdit, clipboard: Clipboard, keys: []const Key) !void {
    for (keys) |key| try testing.expect(edit.handleKey(key, clipboard));
}

test "editing at the caret steps over whole multi-byte characters" {
    var edit: LineEdit = .{};
    edit.insert("a\u{20ac}b");
    try pressKeys(&edit, .none, &.{ .left, .left });
    try testing.expectEqualStrings("a", edit.beforeCaret());
    edit.insert("x");
    try testing.expectEqualStrings("ax\u{20ac}b", edit.text());
    try pressKeys(&edit, .none, &.{.delete});
    try testing.expectEqualStrings("axb", edit.text());
    try pressKeys(&edit, .none, &.{ .end, .backspace, .backspace });
    try testing.expectEqualStrings("a", edit.text());
    try pressKeys(&edit, .none, &.{ .home, .backspace, .left });
    try testing.expectEqual(0, edit.caret);
    try pressKeys(&edit, .none, &.{ .end, .delete, .right });
    try testing.expectEqualStrings("a", edit.text());
    try testing.expectEqual(1, edit.caret);
}

test "input past the line limit is cut on a character boundary" {
    var edit: LineEdit = .{};
    const filler: [max_len - 2]u8 = @splat('a');
    edit.set(&filler);
    edit.insert("\u{20ac}");
    try testing.expectEqual(max_len - 2, edit.len);
    edit.insert("bcd");
    try testing.expectEqual(max_len, edit.len);
    try testing.expectEqualStrings("bc", edit.text()[max_len - 2 ..]);
}

test "a selection is replaced by typing, deleted by either key, and left by an arrow at its own end" {
    var edit: LineEdit = .{};
    edit.set("one \u{3b1}\u{3b2} two");
    try pressKeys(&edit, .none, &.{ .word_left, .left, .select_word_left });
    try expectLine(&edit, "one \u{3b1}\u{3b2} two", "\u{3b1}\u{3b2}");
    edit.insert("x");
    try expectLine(&edit, "one x two", "");
    try pressKeys(&edit, .none, &.{ .select_left, .backspace });
    try expectLine(&edit, "one  two", "");
    try pressKeys(&edit, .none, &.{ .select_home, .right });
    try testing.expectEqual(4, edit.caret);
    try pressKeys(&edit, .none, &.{ .select_home, .left });
    try testing.expectEqual(0, edit.caret);
    try pressKeys(&edit, .none, &.{ .select_right, .select_right, .select_left, .delete });
    try expectLine(&edit, "ne  two", "");
    try pressKeys(&edit, .none, &.{ .select_all, .delete });
    try expectLine(&edit, "", "");
}

test "every key is safe on an empty line" {
    var fake: Clipboard.Fake = .{};
    var edit: LineEdit = .{};
    for (std.enums.values(Key)) |key| _ = edit.handleKey(key, fake.clipboard());
    edit.press(0, .word);
    edit.drag(0);
    edit.insert("\n");
    try expectLine(&edit, "", "");
    try testing.expectEqual(0, edit.caret);
}

test "copy and cut write only a selection, and paste replaces one" {
    var fake: Clipboard.Fake = .{};
    var edit: LineEdit = .{};
    edit.set("one two");
    try pressKeys(&edit, fake.clipboard(), &.{ .select_word_left, .copy, .end, .copy, .cut });
    try testing.expectEqualStrings("two", fake.text());
    try pressKeys(&edit, fake.clipboard(), &.{ .select_home, .paste });
    try expectLine(&edit, "two", "");
    try pressKeys(&edit, fake.clipboard(), &.{ .select_left, .cut });
    try expectLine(&edit, "tw", "");
    try testing.expectEqualStrings("o", fake.text());
}

test "a cut that does not reach the clipboard keeps the text" {
    var edit: LineEdit = .{};
    edit.set("one two");
    try pressKeys(&edit, .none, &.{ .select_word_left, .cut });
    try expectLine(&edit, "one two", "two");
}

test "pasted line breaks become one space each, and other control characters are dropped" {
    var fake: Clipboard.Fake = .{};
    _ = fake.clipboard().write("\u{3b1}\r\nb\n\nc\td\x1b[0m\x7f\r\n");
    var edit: LineEdit = .{};
    try pressKeys(&edit, fake.clipboard(), &.{.paste});
    try expectLine(&edit, "\u{3b1} b c d[0m", "");
}

test "a paste past the limit keeps the whole characters that fit, counting the room a selection frees" {
    var fake: Clipboard.Fake = .{};
    _ = fake.clipboard().write("\u{20ac}\u{20ac}\u{20ac}");
    var edit: LineEdit = .{};
    const filler: [max_len]u8 = @splat('a');
    edit.set(&filler);
    try pressKeys(&edit, fake.clipboard(), &.{.paste});
    try testing.expectEqualStrings(&filler, edit.text());
    try pressKeys(&edit, fake.clipboard(), &.{ .home, .select_right, .select_right, .select_right, .select_right, .paste });
    try testing.expectEqual(max_len - 1, edit.len);
    try testing.expectEqualStrings("\u{20ac}a", edit.text()[0..4]);
}

test "dragging selects either way from the press, by whole words after a word" {
    var edit: LineEdit = .{};
    edit.set("one two \u{3b1}\u{3b2}");
    edit.press(5, .character);
    edit.drag(1);
    try testing.expectEqualStrings("ne t", edit.selectedText());
    try testing.expectEqual(1, edit.caret);
    edit.drag(10);
    try testing.expectEqualStrings("wo \u{3b1}", edit.selectedText());

    edit.press(5, .word);
    try testing.expectEqualStrings("two", edit.selectedText());
    edit.drag(5);
    try testing.expectEqualStrings("two", edit.selectedText());
    edit.drag(1);
    try testing.expectEqualStrings("one two", edit.selectedText());
    try testing.expectEqual(0, edit.caret);
    edit.drag(edit.len);
    try testing.expectEqualStrings("two \u{3b1}\u{3b2}", edit.selectedText());
}

test "an edit with the button still down ends the drag" {
    var edit: LineEdit = .{};
    edit.set("one two");
    edit.press(7, .character);
    try pressKeys(&edit, .none, &.{.backspace});
    edit.drag(6);
    try expectLine(&edit, "one tw", "");
    try pressKeys(&edit, .none, &.{.backspace});
    try expectLine(&edit, "one t", "");

    edit.press(5, .character);
    edit.insert("a");
    edit.drag(6);
    edit.insert("b");
    try expectLine(&edit, "one tab", "");

    edit.press(7, .character);
    edit.set("x");
    edit.drag(1);
    try expectLine(&edit, "x", "");
}

test "scrolling follows the caret and leaves no empty room at the end" {
    var edit: LineEdit = .{};
    edit.scrollToCaret(300, 300, 100);
    try testing.expectEqual(200, edit.scroll);
    edit.scrollToCaret(250, 300, 100);
    try testing.expectEqual(200, edit.scroll);
    edit.scrollToCaret(150, 300, 100);
    try testing.expectEqual(150, edit.scroll);
    edit.scrollToCaret(180, 180, 100);
    try testing.expectEqual(80, edit.scroll);
    edit.scrollToCaret(40, 90, 100);
    try testing.expectEqual(0, edit.scroll);
    edit.scrollToCaret(40, 90, -5);
    try testing.expectEqual(40, edit.scroll);
}
