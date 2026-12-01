//! The game data the build converts (`ContentTools.data_dir`):
//! packed models and maps, installed in a `data` folder beside the
//! programs' `bin` folder and mounted over the game tree.

const std = @import("std");
const log = @import("log.zig");
const Vfs = @import("Vfs.zig");

/// Largest file read from the built data, bytes: packed maps and models
/// run far past `Vfs.DirSource`'s default cap.
pub const file_bytes_max = 256 << 20;

/// The built data folder, opened for iteration; null (logged) when there is none.
pub fn open(gpa: std.mem.Allocator, io: std.Io) ?std.Io.Dir {
    const exe_dir = std.process.executableDirPathAlloc(io, gpa) catch return null;
    defer gpa.free(exe_dir);
    const path = std.Io.Dir.path.join(gpa, &.{ exe_dir, "..", "data" }) catch return null;
    defer gpa.free(path);
    return std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        log.warn(.core, "no built data at {s}: {t}", .{ path, err });
        return null;
    };
}

/// A read-only VFS source over `dir`, the folder `open` returned.
pub fn source(io: std.Io, dir: std.Io.Dir) Vfs.DirSource {
    return .{ .io = io, .dir = dir, .max_read_bytes = file_bytes_max };
}
