//! The system clipboard's text. Works while a `Window` exists; main thread only.

const std = @import("std");
const core = @import("core");
const sdl = @import("sdl.zig");
const InputEvent = @import("InputEvent.zig");

const log = core.log;

/// What SDL takes for text, best first; a program often offers one text as several.
const text_types = [_][:0]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "TEXT", "STRING" };

/// Fills `buffer` with the clipboard's UTF-8 text, cut to fit on a character
/// boundary, and returns that part; empty when it holds no text. Waits for
/// the program that owns the text to send it: at most 5 seconds for one that
/// hangs, longer for one that sends it slowly.
pub fn read(buffer: []u8) []const u8 {
    // `getClipboardText` would wait that long again for each type offered.
    const offered = for (text_types) |text_type| {
        if (sdl.hasClipboardData(text_type)) break text_type;
    } else return buffer[0..0];
    const text = sdl.getClipboardData(offered) catch return buffer[0..0];
    defer sdl.free(text.ptr);
    const len = InputEvent.textChunkLen(text, buffer.len);
    @memcpy(buffer[0..len], text[0..len]);
    return buffer[0..len];
}

/// Replaces the clipboard's text with a copy of `utf8`, made with `gpa`
/// and freed before returning. False when that failed, which is logged and
/// keeps the old text.
pub fn write(gpa: std.mem.Allocator, utf8: []const u8) bool {
    const text = gpa.dupeSentinel(u8, utf8, 0) catch {
        log.warn(.platform, "copying to the clipboard failed: out of memory", .{});
        return false;
    };
    defer gpa.free(text);
    sdl.setClipboardText(text) catch {
        log.warn(.platform, "copying to the clipboard failed: {s}", .{sdl.getError()});
        return false;
    };
    return true;
}
