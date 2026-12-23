//! Where characters and words start and end in one line of UTF-8, for
//! moving a caret and selecting. Offsets are bytes; invalid UTF-8 never
//! breaks them, as a stray continuation byte counts with what is before it.

const std = @import("std");

/// The bytes from `start` up to `end`, `start` never after `end`.
pub const Range = struct {
    start: usize = 0,
    end: usize = 0,
};

/// Where the character before `offset` starts; 0 at the start.
pub fn previousCharacter(utf8: []const u8, offset: usize) usize {
    var i = offset;
    while (i > 0) {
        i -= 1;
        if (!isContinuationByte(utf8[i])) break;
    }
    return i;
}

/// Where the character at `offset` ends; the text's length at the end.
pub fn nextCharacter(utf8: []const u8, offset: usize) usize {
    if (offset == utf8.len) return offset;
    var i = offset + 1;
    while (i < utf8.len and isContinuationByte(utf8[i])) i += 1;
    return i;
}

/// Where the word before `offset` starts, past any spaces between.
pub fn previousWord(utf8: []const u8, offset: usize) usize {
    var i = offset;
    while (i > 0 and kindAt(utf8, i - 1) == .space) i -= 1;
    return runStart(utf8, i);
}

/// Where the word after `offset` ends, past any spaces between.
pub fn nextWord(utf8: []const u8, offset: usize) usize {
    var i = offset;
    while (i < utf8.len and kindAt(utf8, i) == .space) i += 1;
    return runEnd(utf8, i);
}

/// The word around `offset`, or the run of spaces or of punctuation there;
/// at the text's end, the last one.
pub fn wordAt(utf8: []const u8, offset: usize) Range {
    if (utf8.len == 0) return .{};
    const inside = @min(offset, utf8.len - 1);
    return .{ .start = runStart(utf8, inside + 1), .end = runEnd(utf8, inside) };
}

/// The longest prefix of `utf8` within `max` bytes that ends on a character boundary.
pub fn fitLen(utf8: []const u8, max: usize) usize {
    if (utf8.len <= max) return utf8.len;
    var len = max;
    while (len > 0 and isContinuationByte(utf8[len])) len -= 1;
    return len;
}

pub fn isContinuationByte(byte: u8) bool {
    return byte & 0b1100_0000 == 0b1000_0000;
}

const Kind = enum { word, space, punctuation };

/// A character's bytes are all of one kind, so runs end on character boundaries.
fn kindAt(utf8: []const u8, i: usize) Kind {
    const byte = utf8[i];
    if (byte == ' ' or byte == '\t') return .space;
    if (byte >= 0x80 or byte == '_' or std.ascii.isAlphanumeric(byte)) return .word;
    if (byte == '.' and isDigitAt(utf8, i -% 1) and isDigitAt(utf8, i + 1)) return .word;
    return .punctuation;
}

fn isDigitAt(utf8: []const u8, i: usize) bool {
    return i < utf8.len and std.ascii.isDigit(utf8[i]);
}

/// Where the run that ends at `end` starts.
fn runStart(utf8: []const u8, end: usize) usize {
    if (end == 0) return 0;
    const kind = kindAt(utf8, end - 1);
    var i = end - 1;
    while (i > 0 and kindAt(utf8, i - 1) == kind) i -= 1;
    return i;
}

/// Where the run that starts at `start` ends.
fn runEnd(utf8: []const u8, start: usize) usize {
    if (start == utf8.len) return start;
    const kind = kindAt(utf8, start);
    var i = start + 1;
    while (i < utf8.len and kindAt(utf8, i) == kind) i += 1;
    return i;
}

const testing = std.testing;

fn expectWord(expected: []const u8, utf8: []const u8, offset: usize) !void {
    const range = wordAt(utf8, offset);
    try testing.expectEqualStrings(expected, utf8[range.start..range.end]);
}

test "a word is a name, a number, spaces, or punctuation, and may be multi-byte" {
    const line = "sv_gravity  -12.5; \u{3b1}\u{3b2}\u{20ac}x.";
    try expectWord("sv_gravity", line, 0);
    try expectWord("sv_gravity", line, 9);
    try expectWord("  ", line, 10);
    try expectWord("-", line, 12);
    try expectWord("12.5", line, 15);
    try expectWord(";", line, 17);
    try expectWord("\u{3b1}\u{3b2}\u{20ac}x", line, 21);
    try expectWord(".", line, line.len);
    try expectWord("", "", 0);
}

test "word steps skip spaces and stop at each end of the text" {
    const line = "  ab, \u{3b1}\u{3b2} ";
    try testing.expectEqual(4, nextWord(line, 0));
    try testing.expectEqual(5, nextWord(line, 4));
    try testing.expectEqual(10, nextWord(line, 5));
    try testing.expectEqual(line.len, nextWord(line, 10));
    try testing.expectEqual(6, previousWord(line, line.len));
    try testing.expectEqual(4, previousWord(line, 6));
    try testing.expectEqual(2, previousWord(line, 4));
    try testing.expectEqual(0, previousWord(line, 2));
}

test "characters step whole, also over invalid UTF-8" {
    const line = "a\u{20ac}\x80\x80b\xff";
    try testing.expectEqual(1, nextCharacter(line, 0));
    try testing.expectEqual(6, nextCharacter(line, 1));
    try testing.expectEqual(1, previousCharacter(line, 6));
    try testing.expectEqual(line.len, nextCharacter(line, line.len));
    try testing.expectEqual(0, previousCharacter(line, 0));
}
