//! Text shared with other programs. The UI cannot reach the platform, so
//! the client gives it this.

const std = @import("std");

/// Borrows `ctx`. Main thread only.
pub const Clipboard = @This();

ctx: ?*anyopaque = null,
/// Fills `buffer` with the clipboard's text, cut to fit on a character
/// boundary, and returns that part; empty when there is none.
readFn: *const fn (ctx: ?*anyopaque, buffer: []u8) []const u8,
/// Replaces the clipboard's text with a copy of `utf8`; false when it could not.
writeFn: *const fn (ctx: ?*anyopaque, utf8: []const u8) bool,

/// Always empty, and takes nothing.
pub const none: Clipboard = .{ .readFn = readNothing, .writeFn = writeNothing };

/// See `readFn`.
pub fn read(clipboard: Clipboard, buffer: []u8) []const u8 {
    return clipboard.readFn(clipboard.ctx, buffer);
}

/// See `writeFn`.
pub fn write(clipboard: Clipboard, utf8: []const u8) bool {
    return clipboard.writeFn(clipboard.ctx, utf8);
}

fn readNothing(_: ?*anyopaque, buffer: []u8) []const u8 {
    return buffer[0..0];
}

fn writeNothing(_: ?*anyopaque, _: []const u8) bool {
    return false;
}

/// A clipboard of its own for tests, which must not touch the system's.
pub const Fake = struct {
    buffer: [4096]u8 = undefined,
    len: usize = 0,

    pub fn clipboard(fake: *Fake) Clipboard {
        return .{ .ctx = fake, .readFn = readFake, .writeFn = writeFake };
    }

    pub fn text(fake: *const Fake) []const u8 {
        return fake.buffer[0..fake.len];
    }

    fn readFake(ctx: ?*anyopaque, buffer: []u8) []const u8 {
        const fake: *const Fake = @ptrCast(@alignCast(ctx.?));
        const len = @import("text_units.zig").fitLen(fake.text(), buffer.len);
        @memcpy(buffer[0..len], fake.buffer[0..len]);
        return buffer[0..len];
    }

    fn writeFake(ctx: ?*anyopaque, utf8: []const u8) bool {
        const fake: *Fake = @ptrCast(@alignCast(ctx.?));
        @memcpy(fake.buffer[0..utf8.len], utf8);
        fake.len = utf8.len;
        return true;
    }
};
