//! Routes input events to the console: the toggle key always, and while
//! it is open every key press, wheel turn, and typed text, so binds stay
//! quiet while typing.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const ui = @import("ui");

const InputEvent = platform.InputEvent;
const Console = ui.Console;

/// Opens and closes the console (Source-style).
pub const toggle_key: InputEvent.Key = .@"`";

/// Hands `event` to `console` if it wants it; true when it took the event
/// and binds should not see it. Key releases are never taken, so a bind
/// held when the console opens still sees its release.
pub fn route(console: *Console, commands: *core.CommandRegistry, event: InputEvent) std.mem.Allocator.Error!bool {
    switch (event.kind) {
        .key => |change| {
            if (!change.down) return false;
            if (change.key == toggle_key) {
                if (!change.repeat) try console.handleKey(.toggle, commands);
                return true;
            }
            if (!console.is_open) return false;
            if (consoleKey(change.key)) |key| try console.handleKey(key, commands);
            return true;
        },
        .wheel => |wheel| {
            if (!console.is_open) return false;
            console.handleWheel(@floatFromInt(wheel.y));
            return true;
        },
        .text => |*text| {
            if (!console.is_open) return false;
            console.handleText(text.slice());
            return true;
        },
        .mouse_motion => return false,
    }
}

fn consoleKey(key: InputEvent.Key) ?Console.Key {
    return switch (key) {
        .escape => .close,
        .enter, .kp_enter => .enter,
        .backspace => .backspace,
        .del => .delete,
        .leftarrow => .left,
        .rightarrow => .right,
        .home => .home,
        .end => .end,
        .uparrow => .history_older,
        .downarrow => .history_newer,
        .tab => .complete,
        .pgup => .page_up,
        .pgdn => .page_down,
        else => null,
    };
}

fn keyEvent(key: InputEvent.Key, down: bool) InputEvent {
    return .{ .time_ns = 0, .kind = .{ .key = .{ .key = key, .down = down } } };
}

test "the open console takes presses but never releases, and the toggle key always" {
    var console: Console = undefined;
    try console.init(std.testing.allocator);
    defer console.deinit();
    var cvars = core.CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = core.CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();

    try std.testing.expect(!try route(&console, &commands, keyEvent(.w, true)));
    try std.testing.expect(try route(&console, &commands, keyEvent(toggle_key, true)));
    try std.testing.expect(console.is_open);
    try std.testing.expect(try route(&console, &commands, keyEvent(.w, true)));
    try std.testing.expect(!try route(&console, &commands, keyEvent(.w, false)));
    try std.testing.expect(try route(&console, &commands, keyEvent(.escape, true)));
    try std.testing.expect(!console.is_open);
}
