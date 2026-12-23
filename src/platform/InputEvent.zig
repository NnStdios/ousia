//! One input event in engine terms, independent of SDL. Plain data with no
//! pointers, so it can be queued, copied to the simulation, and recorded.

const std = @import("std");

/// An input event, stamped with when the OS saw it.
pub const InputEvent = @This();

/// Longest UTF-8 text a single `Text` event carries; longer input arrives
/// as several events, split on character boundaries.
pub const max_text_len = 15;

/// Nanoseconds on SDL's monotonic clock; only differences are meaningful.
time_ns: u64,
kind: Kind,

/// What happened.
pub const Kind = union(enum) {
    key: KeyChange,
    mouse_motion: MouseMotion,
    /// Whole wheel notches, never zero on both axes; positive `y` is away
    /// from the user, positive `x` to the right.
    wheel: struct { x: i32, y: i32 },
    text: Text,
};

/// The mouse moved.
pub const MouseMotion = struct {
    /// Raw relative motion in mouse units; unaffected by pointer clamping.
    dx: f32,
    dy: f32,
    /// The cursor's new position in window coordinates (`Window.size` units,
    /// origin top-left); meaningless while relative mouse mode is on.
    x: f32,
    y: f32,
};

/// A key or mouse button going down or up.
pub const KeyChange = struct {
    key: Key,
    down: bool,
    /// An OS auto-repeat of a held key; binds ignore these.
    repeat: bool = false,
    /// Held with it; always empty for mouse buttons.
    modifiers: Modifiers = .{},
    /// What the key types on the user's keyboard layout with nothing held,
    /// for shortcuts named after a letter, such as Ctrl+C; 0 when nothing.
    /// Layouts without Latin letters give the QWERTY one.
    character: u21 = 0,
};

/// Keys held together with another, left or right.
pub const Modifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
};

/// Typed UTF-8 text; only arrives while text input is on.
pub const Text = struct {
    len: u8,
    bytes: [max_text_len]u8,

    /// The text as a slice.
    pub fn slice(text: *const Text) []const u8 {
        return text.bytes[0..text.len];
    }
};

/// A bindable key, named as in `bind` commands (Source-style). Keyboard
/// keys are physical positions: `w` is the key where QWERTY has W.
pub const Key = enum {
    // zig fmt: off
    a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z,
    @"0", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9",
    f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12,
    kp_0, kp_1, kp_2, kp_3, kp_4, kp_5, kp_6, kp_7, kp_8, kp_9,
    kp_enter, kp_plus, kp_minus, kp_multiply, kp_slash, kp_del,
    space, enter, escape, tab, backspace, capslock,
    shift, rshift, ctrl, rctrl, alt, ralt,
    uparrow, downarrow, leftarrow, rightarrow,
    ins, del, home, end, pgup, pgdn, pause,
    semicolon, @"'", @"`", @",", @".", @"/", @"\\", @"-", @"=", @"[", @"]",
    mouse1, mouse2, mouse3, mouse4, mouse5, mwheelup, mwheeldown,
    // zig fmt: on

    /// Parses a bind name, ignoring ASCII case; null when unknown.
    pub fn parse(name: []const u8) ?Key {
        var lower: [16]u8 = undefined;
        if (name.len > lower.len) return null;
        return std.meta.stringToEnum(Key, std.ascii.lowerString(&lower, name));
    }
};

/// Length of the longest prefix of `text` that fits in `max` bytes without
/// cutting a UTF-8 character; never 0 for non-empty valid UTF-8.
pub fn textChunkLen(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var len = max;
    while (len > 0 and isContinuationByte(text[len])) len -= 1;
    return len;
}

fn isContinuationByte(byte: u8) bool {
    return byte & 0b1100_0000 == 0b1000_0000;
}

test "Key.parse ignores case and rejects unknown names" {
    try std.testing.expectEqual(@as(?Key, .mouse1), Key.parse("MOUSE1"));
    try std.testing.expectEqual(@as(?Key, .@"["), Key.parse("["));
    try std.testing.expectEqual(@as(?Key, null), Key.parse("nokey"));
    try std.testing.expectEqual(@as(?Key, null), Key.parse("a_name_far_too_long_for_a_key"));
}

test "textChunkLen never splits a UTF-8 character" {
    try std.testing.expectEqual(@as(usize, 3), textChunkLen("abc", 15));
    // "ab" then a 3-byte euro sign: a 4-byte budget stops before the euro sign.
    try std.testing.expectEqual(@as(usize, 2), textChunkLen("ab\u{20ac}", 4));
    try std.testing.expectEqual(@as(usize, 5), textChunkLen("ab\u{20ac}d", 5));
}
