//! Levelled, scoped logging to stderr and a file, with an optional structured
//! sink for the in-game console.

const std = @import("std");
const builtin = @import("builtin");

/// Entry severity. The enum order is also the filter order.
pub const Level = enum(u8) {
    debug,
    info,
    warn,
    err,
};

/// Subsystem an entry came from: one per engine layer plus the two apps.
pub const Scope = enum {
    core,
    physics,
    sim,
    net,
    modules,
    platform,
    render,
    ui,
    audio,
    vr,
    app,
    client,
    server,
};

/// Receives entries at or above the sink level, already formatted. `write`
/// is called with the stderr lock held, from whatever thread logged: it
/// must not log and must not block. Calls never overlap.
pub const Sink = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, level: Level, scope: Scope, elapsed_ms: u64, message: []const u8) void,
};

const default_min_level: Level = if (builtin.mode == .debug) .debug else .info;

/// Tests check entries through a sink, so stderr stays quiet in test builds
/// and the build runner only reports tests with unexpected output.
const writes_stderr = !builtin.is_test;

const truncation_marker = "...(log message truncated)";

// The logger is the sanctioned global. The levels and sink are atomics so
// any thread can log once `init` has run; `io` and the epoch are write-once
// at startup. Until then (and in tests) std's debug `Io` stands in.
var min_level = std.atomic.Value(Level).init(default_min_level);
var sink_min_level = std.atomic.Value(Level).init(Level.debug);
var sink = std.atomic.Value(?*const Sink).init(null);
/// Read and set only with the stderr lock held.
var file: ?std.Io.File = null;
var io: std.Io = std.Options.debug_io;
var start_ms: i64 = 0;

/// Makes the logger use `engine_io` for stderr and time, and captures the
/// uptime epoch. Call once, before any thread that logs starts. Without it,
/// elapsed time counts from system boot (harmless in tests).
pub fn init(engine_io: std.Io) void {
    io = engine_io;
    start_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// Sets the minimum level written to stderr and to the file. Any thread.
pub fn setLevel(level: Level) void {
    min_level.store(level, .release);
}

/// Sets the minimum level delivered to the sink (default: `debug`),
/// independent of the stderr level. Any thread.
pub fn setSinkLevel(level: Level) void {
    sink_min_level.store(level, .release);
}

/// Installs a sink, or removes it when `new_sink` is null; the sink and
/// its context must stay valid until removed. Any thread.
pub fn setSink(new_sink: ?*const Sink) void {
    sink.store(new_sink, .release);
}

/// Writes to `new_file` too what goes to stderr, or no longer when null. It
/// must stay open until replaced. Any thread.
pub fn setFile(new_file: ?std.Io.File) void {
    var buffer: [1]u8 = undefined;
    _ = lockStderr(&buffer);
    defer io.unlockStderr();
    file = new_file;
}

/// Logs at debug level; release builds drop it from stderr unless a sink wants it.
pub fn debug(scope: Scope, comptime fmt: []const u8, args: anytype) void {
    log(.debug, scope, fmt, args);
}

/// Logs at info level.
pub fn info(scope: Scope, comptime fmt: []const u8, args: anytype) void {
    log(.info, scope, fmt, args);
}

/// Logs a warning.
pub fn warn(scope: Scope, comptime fmt: []const u8, args: anytype) void {
    log(.warn, scope, fmt, args);
}

/// Logs an error.
pub fn err(scope: Scope, comptime fmt: []const u8, args: anytype) void {
    log(.err, scope, fmt, args);
}

fn log(level: Level, scope: Scope, comptime fmt: []const u8, args: anytype) void {
    const lv = @backingInt(level);
    const min = @backingInt(min_level.load(.acquire));
    const sink_min = @backingInt(sink_min_level.load(.acquire));
    const active_sink = sink.load(.acquire);
    const sink_wants = active_sink != null and lv >= sink_min;
    const is_written = lv >= min;
    // In release builds min_level sits above debug, so this also saves the
    // formatting work of debug calls when no sink wants them.
    if (!sink_wants and !is_written) return;

    var msg_buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&msg_buf);
    const message_len = if (w.print(fmt, args)) |_| w.buffered().len else |_| marker: {
        // The fixed writer may reject a chunk that does not fit without
        // writing it; only `buffered()` bytes are initialised.
        const pos = @min(w.buffered().len, msg_buf.len - truncation_marker.len);
        // The cut may split a UTF-8 sequence; acceptable for a truncated line.
        @memcpy(msg_buf[pos..][0..truncation_marker.len], truncation_marker);
        break :marker pos + truncation_marker.len;
    };
    const message = msg_buf[0..message_len];

    const elapsed = uptimeMillis();
    var stderr_buf: [256]u8 = undefined;
    const stderr = lockStderr(&stderr_buf);
    // The sink runs under the stderr lock so entries stay ordered and sink
    // calls are serialised without the sink needing its own lock.
    if (sink_wants) active_sink.?.write(active_sink.?.ctx, level, scope, elapsed, message);
    if (is_written) {
        var line_buf: [msg_buf.len + 64]u8 = undefined;
        const line = formatLine(&line_buf, elapsed, level, scope, message);
        // Best effort: a failing write must never take the caller down.
        if (writes_stderr) stderr.file_writer.interface.writeAll(line) catch {};
        if (file) |to| writeUncanceled(to, line) catch {};
    }
    io.unlockStderr();
}

/// Logging must not be cut short by a cancel request on the calling task.
fn lockStderr(buffer: []u8) std.Io.LockedStderr {
    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    return io.lockStderr(buffer, null) catch |e| switch (e) {
        error.Canceled => unreachable, // cancel protection is on
    };
}

fn writeUncanceled(to: std.Io.File, line: []const u8) !void {
    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    try to.writeStreamingAll(io, line);
}

fn formatLine(buf: []u8, elapsed_ms: u64, level: Level, scope: Scope, message: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "[{d:>6}.{d:0>3}] [{s}] [{s}] {s}\n", .{
        @divTrunc(elapsed_ms, 1000),
        @mod(elapsed_ms, 1000),
        @tagName(level),
        @tagName(scope),
        message,
    }) catch unreachable; // buf must outsize message by 64 bytes; the prefix needs less
}

fn uptimeMillis() u64 {
    const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    return @intCast(now - start_ms);
}

const testing = std.testing;

const TestSink = struct {
    var calls: usize = 0;
    var level: Level = undefined;
    var scope: Scope = undefined;
    var message_buf: [4096]u8 = undefined;
    var message_len: usize = 0;

    var dummy: u8 = 0;
    const sink: Sink = .{ .ctx = &dummy, .write = write };

    fn write(ctx: *anyopaque, l: Level, s: Scope, elapsed_ms: u64, msg: []const u8) void {
        _ = ctx;
        _ = elapsed_ms;
        calls += 1;
        level = l;
        scope = s;
        message_len = @min(msg.len, message_buf.len);
        @memcpy(message_buf[0..message_len], msg[0..message_len]);
    }

    fn message() []const u8 {
        return message_buf[0..message_len];
    }

    fn reset() void {
        calls = 0;
        message_len = 0;
    }
};

test "entries below the minimum level are dropped, the rest reach the sink" {
    TestSink.reset();
    setSink(&TestSink.sink);
    defer setSink(null);
    setLevel(.warn);
    defer setLevel(default_min_level);
    setSinkLevel(.warn);
    defer setSinkLevel(.debug);

    debug(.sim, "nope", .{});
    info(.sim, "nope {d}", .{1});
    try testing.expectEqual(@as(usize, 0), TestSink.calls);

    err(.net, "hello {s}", .{"world"});
    try testing.expectEqual(@as(usize, 1), TestSink.calls);
    try testing.expectEqual(Level.err, TestSink.level);
    try testing.expectEqual(Scope.net, TestSink.scope);
    try testing.expectEqualStrings("hello world", TestSink.message());
}

test "the sink level is independent of the stderr level" {
    TestSink.reset();
    setSink(&TestSink.sink);
    defer setSink(null);
    setLevel(.err);
    defer setLevel(default_min_level);
    setSinkLevel(.debug);
    defer setSinkLevel(.debug);

    info(.sim, "console only", .{});

    try testing.expectEqual(@as(usize, 1), TestSink.calls);
    try testing.expectEqualStrings("console only", TestSink.message());
}

test "an overflowing message keeps its head plus a truncation marker" {
    TestSink.reset();
    setSink(&TestSink.sink);
    defer setSink(null);
    setLevel(.err);
    defer setLevel(default_min_level);

    // The second argument straddles the buffer limit mid-chunk.
    const head: [4000]u8 = @splat('x');
    const tail: [200]u8 = @splat('y');
    info(.core, "{s}{s}", .{ &head, &tail });

    try testing.expectEqual(@as(usize, 1), TestSink.calls);
    const msg = TestSink.message();
    try testing.expect(std.mem.endsWith(u8, msg, truncation_marker));
    // Every byte before the marker must be initialised body, never garbage.
    const body = msg[0 .. msg.len - truncation_marker.len];
    try testing.expect(body.len > 0);
    try testing.expectEqual(@as(u8, 'x'), body[0]);
    for (body) |c| {
        try testing.expect(c == 'x' or c == 'y');
    }
}

test "line prefix formatting across second and millisecond rollover" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "[     0.000] [err] [net] hi\n",
        formatLine(&buf, 0, .err, .net, "hi"),
    );
    try testing.expectEqualStrings(
        "[     0.999] [debug] [sim] hi\n",
        formatLine(&buf, 999, .debug, .sim, "hi"),
    );
    try testing.expectEqualStrings(
        "[     1.000] [info] [core] hi\n",
        formatLine(&buf, 1000, .info, .core, "hi"),
    );
    try testing.expectEqualStrings(
        "[    12.345] [warn] [ui] hi\n",
        formatLine(&buf, 12345, .warn, .ui, "hi"),
    );
}

test "the file gets the entries that are written, until it is taken away" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const to = try tmp.dir.createFile(testing.io, "log.txt", .{});
    defer to.close(testing.io);
    setLevel(.warn);
    defer setLevel(default_min_level);

    setFile(to);
    info(.sim, "too low", .{});
    err(.render, "the GPU {s}", .{"stopped"});
    setFile(null);
    err(.render, "too late", .{});

    var buffer: [256]u8 = undefined;
    const text = try tmp.dir.readFile(testing.io, "log.txt", &buffer);
    try testing.expect(std.mem.endsWith(u8, text, "[err] [render] the GPU stopped\n"));
    try testing.expectEqual(1, std.mem.count(u8, text, "\n"));
}
