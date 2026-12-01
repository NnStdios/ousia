//! Sound for an `app.App`. Leave this layer out for a game with none.

const std = @import("std");

/// The app's sound.
pub const AppAudio = @import("AppAudio.zig");

test {
    std.testing.refAllDecls(AppAudio);
}
