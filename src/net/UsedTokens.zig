const std = @import("std");
const ConnectToken = @import("ConnectToken.zig");
const Timestamp = std.Io.Timestamp;

/// The connect tokens a server has accepted, each kept until it expires, so a
/// token opens one connection however often its packet is replayed.
/// Allocates nothing. Not thread-safe.
pub const UsedTokens = @This();

entries: [capacity]Entry = undefined,
len: usize = 0,

/// Tokens remembered at once. A server accepting more connections than this
/// within one `ConnectToken.lifetime` refuses the extra ones until older
/// tokens expire.
pub const capacity = 1024;

pub const empty: UsedTokens = .{};

pub const ClaimError = error{
    /// The token was already claimed.
    Replayed,
    /// Too many unexpired tokens; the client may retry later.
    Full,
};

const Entry = struct {
    id: ConnectToken.Id,
    expires_at: Timestamp,
};

/// Records a token as used, refusing one claimed before. Claim only tokens
/// that opened, so a forged one cannot take a slot.
pub fn claim(used: *UsedTokens, now: Timestamp, id: ConnectToken.Id, expires_at: Timestamp) ClaimError!void {
    used.forgetExpired(now);
    for (used.entries[0..used.len]) |entry| {
        if (std.mem.eql(u8, &entry.id, &id)) return error.Replayed;
    }
    if (used.len == capacity) return error.Full;
    used.entries[used.len] = .{ .id = id, .expires_at = expires_at };
    used.len += 1;
}

fn forgetExpired(used: *UsedTokens, now: Timestamp) void {
    var index: usize = 0;
    while (index < used.len) {
        if (now.compare(.gte, used.entries[index].expires_at)) {
            used.len -= 1;
            used.entries[index] = used.entries[used.len];
        } else {
            index += 1;
        }
    }
}

const testing = std.testing;

fn atSeconds(seconds: i64) Timestamp {
    return .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s);
}

fn testId(n: u16) ConnectToken.Id {
    var id: ConnectToken.Id = @splat(0);
    std.mem.writeInt(u16, id[0..2], n, .little);
    return id;
}

test "a token is claimed once, and its slot frees when it expires" {
    var used: UsedTokens = .empty;
    try used.claim(atSeconds(0), testId(1), atSeconds(10));
    try used.claim(atSeconds(0), testId(2), atSeconds(5));
    try testing.expectError(error.Replayed, used.claim(atSeconds(4), testId(1), atSeconds(10)));
    try testing.expectError(error.Replayed, used.claim(atSeconds(4), testId(2), atSeconds(5)));
    try used.claim(atSeconds(5), testId(3), atSeconds(15));
    try testing.expectEqual(2, used.len);
}

test "when full, new tokens are refused until old ones expire" {
    var used: UsedTokens = .empty;
    for (0..capacity) |i| try used.claim(atSeconds(0), testId(@intCast(i)), atSeconds(10 + @as(i64, @intCast(i % 2))));
    try testing.expectError(error.Full, used.claim(atSeconds(1), testId(capacity), atSeconds(11)));
    try used.claim(atSeconds(10), testId(capacity), atSeconds(20));
    try testing.expectEqual(capacity / 2 + 1, used.len);
    try testing.expectError(error.Replayed, used.claim(atSeconds(10), testId(1), atSeconds(11)));
}
