//! Carries log entries from the logger's sink to the console without
//! locking: a byte ring with one writer at a time (the logger serialises
//! sink calls) and one reader thread.

const std = @import("std");
const core = @import("core");

const log = core.log;

/// Owns its ring; free with `deinit`. Must not move while installed.
/// `push` may run on any thread; `pop` and `takeDropped` belong to one
/// reader thread.
pub const LogQueue = @This();

/// Longest message kept per entry, the logger's own limit; longer ones are cut.
pub const max_message_len = 4096;

const header_len = 4;

buffer: []u8,
/// Bytes ever written and ever read; their difference is what is queued.
head: std.atomic.Value(usize) = .init(0),
tail: std.atomic.Value(usize) = .init(0),
/// Entries dropped since the reader last asked, because the ring was full.
dropped: std.atomic.Value(usize) = .init(0),
sink: log.Sink,

/// One queued entry; `message` points into the reader's buffer.
pub const Entry = struct {
    level: log.Level,
    scope: log.Scope,
    message: []const u8,
};

/// A queue holding up to `capacity` bytes of entries (a power of two).
pub fn init(queue: *LogQueue, gpa: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!void {
    std.debug.assert(std.math.isPowerOfTwo(capacity) and capacity > header_len);
    queue.* = .{
        .buffer = try gpa.alloc(u8, capacity),
        .sink = .{ .ctx = queue, .write = sinkWrite },
    };
}

/// Frees the ring; uninstall first if installed.
pub fn deinit(queue: *LogQueue, gpa: std.mem.Allocator) void {
    gpa.free(queue.buffer);
}

/// Makes the logger feed this queue.
pub fn install(queue: *LogQueue) void {
    log.setSink(&queue.sink);
}

/// Stops the logger feeding any queue.
pub fn uninstall(_: *LogQueue) void {
    log.setSink(null);
}

fn sinkWrite(ctx: *anyopaque, level: log.Level, scope: log.Scope, elapsed_ms: u64, message: []const u8) void {
    _ = elapsed_ms;
    const queue: *LogQueue = @ptrCast(@alignCast(ctx));
    queue.push(level, scope, message);
}

/// Queues an entry, or counts it as dropped when the ring is full. Never
/// blocks. Calls must not overlap each other.
pub fn push(queue: *LogQueue, level: log.Level, scope: log.Scope, message: []const u8) void {
    const len: u16 = @intCast(@min(message.len, max_message_len));
    // Writers are serialised by the caller, so the last writer's head is visible.
    const head = queue.head.load(.monotonic);
    const tail = queue.tail.load(.acquire);
    if (queue.buffer.len - (head - tail) < header_len + len) {
        _ = queue.dropped.fetchAdd(1, .monotonic);
        return;
    }
    const header = [header_len]u8{ @backingInt(level), @intCast(@backingInt(scope)), @truncate(len), @truncate(len >> 8) };
    queue.copyIn(head, &header);
    queue.copyIn(head + header_len, message[0..len]);
    queue.head.store(head + header_len + len, .release);
}

/// The oldest entry, its message copied into `out`; null when empty.
pub fn pop(queue: *LogQueue, out: *[max_message_len]u8) ?Entry {
    const tail = queue.tail.load(.monotonic);
    const head = queue.head.load(.acquire);
    if (tail == head) return null;
    var header: [header_len]u8 = undefined;
    queue.copyOut(tail, &header);
    const len = @as(u16, header[2]) | @as(u16, header[3]) << 8;
    queue.copyOut(tail + header_len, out[0..len]);
    queue.tail.store(tail + header_len + len, .release);
    return .{
        .level = @fromBackingInt(header[0]),
        .scope = @fromBackingInt(@intCast(header[1])),
        .message = out[0..len],
    };
}

/// How many entries were dropped since the last call.
pub fn takeDropped(queue: *LogQueue) usize {
    return queue.dropped.swap(0, .monotonic);
}

fn copyIn(queue: *LogQueue, position: usize, bytes: []const u8) void {
    const start = position & (queue.buffer.len - 1);
    const first = @min(bytes.len, queue.buffer.len - start);
    @memcpy(queue.buffer[start..][0..first], bytes[0..first]);
    @memcpy(queue.buffer[0 .. bytes.len - first], bytes[first..]);
}

fn copyOut(queue: *const LogQueue, position: usize, bytes: []u8) void {
    const start = position & (queue.buffer.len - 1);
    const first = @min(bytes.len, queue.buffer.len - start);
    @memcpy(bytes[0..first], queue.buffer[start..][0..first]);
    @memcpy(bytes[first..], queue.buffer[0 .. bytes.len - first]);
}

test "entries come out in order across the ring's wraparound" {
    var queue: LogQueue = undefined;
    try queue.init(std.testing.allocator, 32);
    defer queue.deinit(std.testing.allocator);
    var out: [max_message_len]u8 = undefined;
    for (0..20) |round| {
        var message_buf: [8]u8 = undefined;
        const message = std.fmt.bufPrint(&message_buf, "msg {d}", .{round}) catch unreachable;
        queue.push(.warn, .net, message);
        queue.push(.info, .ui, "x");
        const first = queue.pop(&out).?;
        try std.testing.expectEqual(log.Level.warn, first.level);
        try std.testing.expectEqual(log.Scope.net, first.scope);
        try std.testing.expectEqualStrings(message, first.message);
        try std.testing.expectEqualStrings("x", queue.pop(&out).?.message);
        try std.testing.expectEqual(null, queue.pop(&out));
    }
    try std.testing.expectEqual(0, queue.takeDropped());
}

test "a full ring drops and counts new entries, keeping the queued ones" {
    var queue: LogQueue = undefined;
    try queue.init(std.testing.allocator, 16);
    defer queue.deinit(std.testing.allocator);
    queue.push(.info, .core, "12345678");
    queue.push(.info, .core, "too long now");
    queue.push(.info, .core, "nope");
    try std.testing.expectEqual(2, queue.takeDropped());
    try std.testing.expectEqual(0, queue.takeDropped());
    var out: [max_message_len]u8 = undefined;
    try std.testing.expectEqualStrings("12345678", queue.pop(&out).?.message);
    try std.testing.expectEqual(null, queue.pop(&out));
    queue.push(.err, .core, "fits again");
    try std.testing.expectEqualStrings("fits again", queue.pop(&out).?.message);
}
