//! Per-user folders the engine writes to.

const std = @import("std");
const core = @import("core");
const sdl = @import("sdl.zig");

const log = core.log;

/// Whose user data a folder holds. Both names become folder names, so no
/// path separators or characters Windows forbids.
pub const App = struct {
    /// The publisher folder that groups a studio's games.
    organisation: [:0]const u8,
    /// Unique among the organisation's games: two games with one name share their saves.
    name: [:0]const u8,
};

/// Failures finding a folder; the SDL reason is logged before returning.
pub const Error = error{UserDataUnavailable} || std.mem.Allocator.Error;

/// `app`'s writable per-user folder for caches and settings, created if
/// missing, ending in a path separator (`~/.local/share/<organisation>/<name>/`
/// on Linux, `%APPDATA%\<organisation>\<name>\` on Windows). The caller owns
/// the returned path.
pub fn userData(gpa: std.mem.Allocator, app: App) Error![]u8 {
    const path = sdl.getPrefPath(app.organisation, app.name) catch {
        log.err(.platform, "finding the user data folder failed: {s}", .{sdl.getError()});
        return error.UserDataUnavailable;
    };
    defer sdl.free(path.ptr);
    return gpa.dupe(u8, path);
}
