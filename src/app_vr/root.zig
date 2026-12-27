//! A headset for an `app.App`. Leave this layer out for a game with none.

const std = @import("std");

/// The app in the headset.
pub const AppVr = @import("AppVr.zig");

test {
    std.testing.refAllDecls(AppVr);
}
