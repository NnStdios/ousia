//! The folders a game reads and writes, mounted in one VFS: the game tree at
//! "/", the built data over it so converted assets appear beside their
//! sources, and the player's own folder, writable, at `user_config.mount_point`.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const user_config = @import("user_config.zig");

/// Must not move after `init`, as `vfs` points into it. Free with `deinit`.
const DataFolders = @This();

/// What is logged, and what the last run logged, in the player's own folder.
const log_path = "log.txt";
const last_log_path = "log_last.txt";

pub const Error = core.Vfs.Error || std.Io.Dir.OpenError;

io: std.Io,
/// The working directory.
game: std.Io.Dir,
/// Null when the build has converted nothing.
built: ?std.Io.Dir,
/// For caches and settings; null (logged) when the game has to run without one.
user: ?std.Io.Dir,
log_file: ?std.Io.File,
vfs: core.Vfs,
game_source: core.Vfs.DirSource,
built_source: core.Vfs.DirSource,
user_source: core.Vfs.DirSource,

/// Opens and mounts every folder there is; failures are logged.
pub fn init(folders: *DataFolders, gpa: std.mem.Allocator, io: std.Io, game: platform.paths.App) Error!void {
    folders.io = io;
    folders.game = std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true }) catch |err| {
        core.log.err(.app, "cannot open the game folder: {t}", .{err});
        return err;
    };
    folders.user = openUserData(gpa, io, game);
    folders.log_file = if (folders.user) |dir| startLog(io, dir) else null;
    folders.built = core.built_data.open(gpa, io);
    folders.vfs = .init(gpa);
    errdefer folders.deinit();
    folders.mount() catch |err| {
        core.log.err(.app, "mounting the game's folders failed: {t}", .{err});
        return err;
    };
}

/// Closes the folders, once nothing reads `vfs`.
pub fn deinit(folders: *DataFolders) void {
    folders.vfs.deinit();
    if (folders.built) |*dir| dir.close(folders.io);
    if (folders.log_file) |file| {
        core.log.setFile(null);
        file.close(folders.io);
    }
    if (folders.user) |*dir| dir.close(folders.io);
    folders.game.close(folders.io);
}

fn mount(folders: *DataFolders) core.Vfs.Error!void {
    folders.game_source = .{ .io = folders.io, .dir = folders.game, .max_read_bytes = core.built_data.file_bytes_max };
    try folders.vfs.mount("/", folders.game_source.source());
    if (folders.built) |dir| {
        folders.built_source = core.built_data.source(folders.io, dir);
        try folders.vfs.mount("/", folders.built_source.source());
    }
    if (folders.user) |dir| {
        folders.user_source = .{ .io = folders.io, .dir = dir, .writable = true, .max_read_bytes = core.built_data.file_bytes_max };
        try folders.vfs.mount(user_config.mount_point, folders.user_source.source());
    }
}

/// Keeps the last run's log, which may say why it ended, and logs to a new file from here on.
fn startLog(io: std.Io, dir: std.Io.Dir) ?std.Io.File {
    dir.rename(log_path, dir, last_log_path, io) catch |err| switch (err) {
        error.FileNotFound => {},
        else => core.log.warn(.app, "cannot keep the last log: {t}", .{err}),
    };
    const file = dir.createFile(io, log_path, .{}) catch |err| {
        core.log.warn(.app, "cannot write {s}: {t}", .{ log_path, err });
        return null;
    };
    core.log.setFile(file);
    return file;
}

fn openUserData(gpa: std.mem.Allocator, io: std.Io, game: platform.paths.App) ?std.Io.Dir {
    const path = platform.paths.userData(gpa, game) catch return null;
    defer gpa.free(path);
    return std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        core.log.warn(.app, "cannot open user data folder {s}: {t}", .{ path, err });
        return null;
    };
}
