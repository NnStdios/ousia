//! Pools whose handles are slots the shaders index by, with memory for all of
//! them from the start, so that slots never move.

const std = @import("std");

/// A `zpool.Pool` with room for all its handles but one. With room for every
/// one it would say it is full from the day it handed out the last, however
/// many were given back since (`UPSTREAM.md`).
pub fn init(comptime Pool: type, gpa: std.mem.Allocator) std.mem.Allocator.Error!Pool {
    return Pool.initCapacity(gpa, Pool.max_capacity - 1) catch error.OutOfMemory;
}

test "slots given back are handed out again, however many were made" {
    const zpool = @import("zpool");
    const Pool = zpool.Pool(4, 28, u8, struct { value: u32 });
    var pool = try init(Pool, std.testing.allocator);
    defer pool.deinit();
    var handles: [Pool.max_capacity - 1]Pool.Handle = undefined;
    for (0..10) |_| {
        for (&handles) |*handle| handle.* = try pool.add(.{ .value = 1 });
        for (handles) |handle| try pool.remove(handle);
    }
}
