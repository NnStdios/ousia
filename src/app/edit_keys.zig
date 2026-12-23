//! Turns key presses into the UI's editing keys, modifiers and the
//! keyboard's layout taken into account.

const std = @import("std");
const platform = @import("platform");
const ui = @import("ui");

const KeyChange = platform.InputEvent.KeyChange;

/// What `change` means to text and widgets; null when nothing.
pub fn fromKey(change: KeyChange) ?ui.Key {
    const shift = change.modifiers.shift;
    // AltGr arrives as Ctrl+Alt on Windows and types characters.
    const ctrl = change.modifiers.ctrl and !change.modifiers.alt;
    if (ctrl) switch (change.character) {
        'a' => return .select_all,
        'c' => return .copy,
        'x' => return .cut,
        'v' => return .paste,
        else => {},
    };
    return switch (change.key) {
        .enter, .kp_enter => .enter,
        .escape => .escape,
        .tab => .tab,
        .backspace => .backspace,
        .del => .delete,
        .leftarrow => if (ctrl) pick(shift, .select_word_left, .word_left) else pick(shift, .select_left, .left),
        .rightarrow => if (ctrl) pick(shift, .select_word_right, .word_right) else pick(shift, .select_right, .right),
        .home => pick(shift, .select_home, .home),
        .end => pick(shift, .select_end, .end),
        else => null,
    };
}

fn pick(shift: bool, selecting: ui.Key, moving: ui.Key) ui.Key {
    return if (shift) selecting else moving;
}

test "shortcuts follow the layout's letters, and AltGr is not Ctrl" {
    const expectEqual = std.testing.expectEqual;
    // On AZERTY the key at QWERTY's Q types an a.
    try expectEqual(.select_all, fromKey(.{ .key = .q, .down = true, .character = 'a', .modifiers = .{ .ctrl = true } }));
    try expectEqual(null, fromKey(.{ .key = .a, .down = true, .character = 'q', .modifiers = .{ .ctrl = true } }));
    try expectEqual(null, fromKey(.{ .key = .v, .down = true, .character = 'v' }));
    try expectEqual(null, fromKey(.{ .key = .v, .down = true, .character = 'v', .modifiers = .{ .ctrl = true, .alt = true } }));
    try expectEqual(.select_word_left, fromKey(.{ .key = .leftarrow, .down = true, .modifiers = .{ .ctrl = true, .shift = true } }));
    try expectEqual(.select_right, fromKey(.{ .key = .rightarrow, .down = true, .modifiers = .{ .shift = true } }));
}
