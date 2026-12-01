//! Packet sequence numbers: 16 bits that wrap around, compared so that the
//! wrap is invisible, and a ring buffer of per-packet data keyed by them.

const std = @import("std");

/// Whether `a` is newer than `b`, treating numbers up to half the range
/// ahead as newer, so 0 is newer than 65535.
pub fn newerThan(a: u16, b: u16) bool {
    return a != b and a -% b < 0x8000;
}

/// A ring of `capacity` entries indexed by sequence number, holding only the
/// newest `capacity` sequences: older ones are "too old" and refused.
/// `capacity` divides 65536, so a sequence keeps its slot across the wrap.
pub fn SequenceBuffer(comptime T: type, comptime capacity: u16) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity) and capacity <= 0x8000);
    return struct {
        const Self = @This();

        entries: [capacity]T = undefined,
        /// The sequence each slot holds, or null for an empty slot.
        sequences: [capacity]?u16 = @splat(null),
        /// The newest sequence ever inserted, or null before the first.
        newest: ?u16 = null,

        pub const empty: Self = .{};

        /// Stores `sequence` and returns its entry, undefined for the caller to
        /// fill, or null when the sequence is too old. Inserting a newer
        /// sequence empties the slots of the sequences it skips.
        pub fn insert(buffer: *Self, sequence: u16) ?*T {
            if (buffer.isTooOld(sequence)) return null;
            if (buffer.newest) |newest| {
                if (newerThan(sequence, newest)) buffer.clearAfter(newest, sequence);
            }
            if (buffer.newest == null or newerThan(sequence, buffer.newest.?)) buffer.newest = sequence;
            const slot = sequence % capacity;
            buffer.sequences[slot] = sequence;
            return &buffer.entries[slot];
        }

        /// The entry stored for `sequence`, or null if it was never inserted,
        /// was overwritten, or is newer than the newest.
        pub fn get(buffer: *Self, sequence: u16) ?*T {
            const newest = buffer.newest orelse return null;
            if (newerThan(sequence, newest) or buffer.isTooOld(sequence)) return null;
            const slot = sequence % capacity;
            if (buffer.sequences[slot] != sequence) return null;
            return &buffer.entries[slot];
        }

        pub fn contains(buffer: *Self, sequence: u16) bool {
            return buffer.get(sequence) != null;
        }

        /// Whether `sequence` is `capacity` or more behind the newest, so it
        /// no longer has a slot of its own.
        pub fn isTooOld(buffer: *const Self, sequence: u16) bool {
            const newest = buffer.newest orelse return false;
            if (newerThan(sequence, newest)) return false;
            return newest -% sequence >= capacity;
        }

        fn clearAfter(buffer: *Self, newest: u16, sequence: u16) void {
            const skipped = sequence -% newest -% 1;
            if (skipped >= capacity) {
                buffer.sequences = @splat(null);
                return;
            }
            for (0..skipped) |i| {
                const cleared = newest +% 1 +% @as(u16, @intCast(i));
                buffer.sequences[cleared % capacity] = null;
            }
        }
    };
}

const testing = std.testing;

test "newerThan sees through the wrap" {
    try testing.expect(newerThan(1, 0));
    try testing.expect(!newerThan(0, 1));
    try testing.expect(!newerThan(5, 5));
    try testing.expect(newerThan(0, 65535));
    try testing.expect(newerThan(10, 65000));
    try testing.expect(!newerThan(65000, 10));
    try testing.expect(newerThan(0x7fff, 0));
    try testing.expect(!newerThan(0x8000, 0));
}

test "a sequence buffer keeps the newest entries and refuses ones too old" {
    var buffer: SequenceBuffer(u32, 8) = .empty;
    try testing.expectEqual(null, buffer.get(0));
    for (0..20) |i| buffer.insert(@intCast(i)).?.* = @intCast(i * 10);

    try testing.expectEqual(19, buffer.newest);
    try testing.expectEqual(190, buffer.get(19).?.*);
    try testing.expectEqual(120, buffer.get(12).?.*);
    try testing.expectEqual(null, buffer.get(11));
    try testing.expect(buffer.isTooOld(11));
    try testing.expectEqual(null, buffer.insert(11));
    try testing.expectEqual(null, buffer.get(20));
}

test "a late sequence inside the window is stored without moving the newest" {
    var buffer: SequenceBuffer(u8, 8) = .empty;
    _ = buffer.insert(10);
    _ = buffer.insert(14);
    try testing.expect(!buffer.contains(12));
    buffer.insert(12).?.* = 1;
    try testing.expectEqual(14, buffer.newest);
    try testing.expect(buffer.contains(12));
    try testing.expect(buffer.contains(10));
}

test "jumping ahead empties the skipped slots, across the wrap" {
    var buffer: SequenceBuffer(u8, 8) = .empty;
    for (65530..65536) |i| _ = buffer.insert(@intCast(i));
    _ = buffer.insert(2);
    try testing.expect(buffer.contains(65535));
    try testing.expect(buffer.contains(2));
    for ([_]u16{ 0, 1 }) |skipped| try testing.expect(!buffer.contains(skipped));

    _ = buffer.insert(1000);
    for (993..1000) |skipped| try testing.expect(!buffer.contains(@intCast(skipped)));
    try testing.expect(buffer.contains(1000));
}

test "a slot is never mistaken for the same sequence a full wrap later" {
    var buffer: SequenceBuffer(u8, 8) = .empty;
    _ = buffer.insert(7);
    _ = buffer.insert(30000);
    _ = buffer.insert(60000);
    _ = buffer.insert(8);
    try testing.expect(!buffer.contains(7));
    try testing.expect(buffer.contains(8));
}
