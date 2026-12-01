//! Finds and reads the system's default UI font on a background thread, so
//! startup never waits for it. Linux asks fontconfig, which answers from
//! its own on-disk cache instead of scanning every font. Other systems have
//! no lookup yet and report no font.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");

const log = core.log;

/// Owns the font file's bytes once found; free with `deinit`. Call from one
/// thread (the main thread); the lookup runs on its own worker.
pub const SystemFonts = @This();

/// The default font, ready for `FontFace.initInCollection`.
pub const Font = struct {
    /// The whole font file; owned by `SystemFonts`, valid until its `deinit`.
    bytes: []const u8,
    /// The face within a collection (`.ttc`); 0 for single fonts.
    index: u32,
    /// Where the file was read from, for logs.
    path: []const u8,
};

/// The generic family asked for; the user's configuration decides which font it is.
const default_family = "sans-serif";

/// Font files larger than this are refused (CJK collections run to ~30 MiB).
const max_font_bytes = 64 * 1024 * 1024;

gpa: std.mem.Allocator,
io: std.Io,
worker: ?std.Thread = null,
/// Set by the worker once `found` is final.
done: std.atomic.Value(bool) = .init(false),
found: ?Font = null,

/// A lookup that has not started; `gpa` must be thread-safe and `io` usable
/// from the worker thread.
pub fn init(gpa: std.mem.Allocator, io: std.Io) SystemFonts {
    return .{ .gpa = gpa, .io = io };
}

/// Waits for the worker if it is still running, then frees the font bytes.
pub fn deinit(fonts: *SystemFonts) void {
    if (fonts.worker) |worker| worker.join();
    if (fonts.found) |font| {
        fonts.gpa.free(font.bytes);
        fonts.gpa.free(font.path);
    }
}

/// Starts the lookup on a worker thread; `fonts` must not move until `deinit`.
/// Call at most once.
pub fn start(fonts: *SystemFonts) std.Thread.SpawnError!void {
    std.debug.assert(fonts.worker == null and !fonts.done.load(.acquire));
    fonts.worker = try std.Thread.spawn(.{}, run, .{fonts});
}

/// The default font, returned by the first call after the lookup finishes;
/// null before then, on every later call, and when no font was found (logged).
/// Never blocks.
pub fn poll(fonts: *SystemFonts) ?Font {
    const worker = fonts.worker orelse return null;
    if (!fonts.done.load(.acquire)) return null;
    worker.join();
    fonts.worker = null;
    return fonts.found;
}

fn run(fonts: *SystemFonts) void {
    defer fonts.done.store(true, .release);
    const started = std.Io.Timestamp.now(fonts.io, .awake);
    fonts.found = fonts.load() catch |err| {
        log.warn(.ui, "system font lookup failed: {t}", .{err});
        return;
    };
    const ms = @as(f64, @floatFromInt(started.durationTo(std.Io.Timestamp.now(fonts.io, .awake)).nanoseconds)) / std.time.ns_per_ms;
    if (fonts.found) |font| {
        log.info(.ui, "system font {s} found and read in {d:.1} ms", .{ font.path, ms });
    } else {
        log.info(.ui, "no system font lookup on this system ({d:.1} ms)", .{ms});
    }
}

const LoadError = std.mem.Allocator.Error || std.Io.Dir.ReadFileAllocError || error{NoDefaultFont};

fn load(fonts: *SystemFonts) LoadError!?Font {
    const location = try findDefault(fonts.gpa) orelse return null;
    errdefer fonts.gpa.free(location.path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(fonts.io, location.path, fonts.gpa, .limited(max_font_bytes));
    return .{ .bytes = bytes, .index = location.index, .path = location.path };
}

/// A font file on disk; `path` is owned by the caller.
const Location = struct {
    path: []const u8,
    index: u32,
};

const findDefault = if (builtin.os.tag == .linux) fontconfigDefault else noDefault;

fn noDefault(_: std.mem.Allocator) LoadError!?Location {
    return null;
}

fn fontconfigDefault(gpa: std.mem.Allocator) LoadError!?Location {
    const fc = @import("fontconfig");
    const pattern = fc.FcNameParse(default_family) orelse return error.OutOfMemory;
    defer fc.FcPatternDestroy(pattern);
    if (fc.FcConfigSubstitute(null, pattern, fc.FcMatchPattern) == fc.FcFalse) return error.OutOfMemory;
    fc.FcDefaultSubstitute(pattern);
    var result: fc.FcResult = undefined;
    const match = fc.FcFontMatch(null, pattern, &result) orelse return error.NoDefaultFont;
    defer fc.FcPatternDestroy(match);
    var file: [*c]fc.FcChar8 = null;
    if (fc.FcPatternGetString(match, fc.FC_FILE, 0, &file) != fc.FcResultMatch) return error.NoDefaultFont;
    var index: c_int = 0;
    if (fc.FcPatternGetInteger(match, fc.FC_INDEX, 0, &index) != fc.FcResultMatch) index = 0;
    return .{ .path = try gpa.dupe(u8, std.mem.span(file)), .index = @intCast(index) };
}
