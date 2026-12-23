//! What any game needs around its own code: a window, settings, a console,
//! fonts, and a frame loop, wired from the layers below. Optional, as those
//! layers work without it. Sound is `app_audio`, for games that want it.

const std = @import("std");

/// The application: create one in `main` and run the game's loop on it.
pub const App = @import("App.zig");

/// Which console line each key runs.
pub const Bindings = @import("Bindings.zig");

/// Turns frame time into fixed ticks.
pub const TickAccumulator = @import("TickAccumulator.zig");

/// Gathers input events for the UI.
pub const UiInput = @import("UiInput.zig");

/// Which keys the console takes.
pub const console_keys = @import("console_keys.zig");

/// Saves and loads the player's settings.
pub const user_config = @import("user_config.zig");

/// The cvars for how the game is shown.
pub const video_cvars = @import("video_cvars.zig");

test {
    std.testing.refAllDecls(App);
    std.testing.refAllDecls(@import("DataFolders.zig"));
    std.testing.refAllDecls(@import("Fonts.zig"));
    _ = Bindings;
    _ = TickAccumulator;
    _ = UiInput;
    _ = console_keys;
    _ = @import("edit_keys.zig");
    _ = user_config;
    _ = video_cvars;
}
