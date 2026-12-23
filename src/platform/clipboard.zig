//! The system clipboard's text. Works while a `Window` exists; main thread only.

const std = @import("std");
const core = @import("core");
const sdl = @import("sdl.zig");
const InputEvent = @import("InputEvent.zig");

const log = core.log;

/// Fills `buffer` with the clipboard's UTF-8 text, cut to fit on a character
/// boundary, and returns that part; empty when it holds no text. Waits for
/// the program that owns the text to send it.
pub fn read(buffer: []u8) []const u8 {
    const text = sdl.getClipboardText();
    defer sdl.free(text.ptr);
    const len = InputEvent.textChunkLen(text, buffer.len);
    @memcpy(buffer[0..len], text[0..len]);
    return buffer[0..len];
}

/// Replaces the clipboard's text with a copy of `utf8`, made with `gpa`
/// and freed before returning. Failure is logged and keeps the old text.
pub fn write(gpa: std.mem.Allocator, utf8: []const u8) void {
    const text = gpa.dupeSentinel(u8, utf8, 0) catch return log.warn(.platform, "copying to the clipboard failed: out of memory", .{});
    defer gpa.free(text);
    sdl.setClipboardText(text) catch log.warn(.platform, "copying to the clipboard failed: {s}", .{sdl.getError()});
}
