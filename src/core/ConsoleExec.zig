//! The console's `exec` policy on top of the VFS: relative game paths
//! only (no absolute paths, no `..`), resolved against the "/" mount, so
//! the console cannot reach outside the game tree.

const std = @import("std");
const CommandRegistry = @import("CommandRegistry.zig");
const Vfs = @import("Vfs.zig");
const vfs_path = @import("vfs_path.zig");

/// Borrows `vfs`; must outlive every `ExecSource` made from it.
pub const ConsoleExec = @This();

vfs: *Vfs,

/// The `exec` source to pass to `CommandRegistry.setExecSource`.
pub fn source(self: *ConsoleExec) CommandRegistry.ExecSource {
    return .{ .ctx = self, .read = read };
}

fn read(ctx: *anyopaque, path: []const u8, allocator: std.mem.Allocator) ?[]u8 {
    const self: *ConsoleExec = @ptrCast(@alignCast(ctx));
    if (!vfs_path.isSafeRelative(path)) return null;
    var full: [vfs_path.max_path_len]u8 = undefined;
    full[0] = '/';
    @memcpy(full[1 .. 1 + path.len], path);
    return self.vfs.read(full[0 .. 1 + path.len], allocator);
}
