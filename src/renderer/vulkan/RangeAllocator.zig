//! Hands out aligned byte ranges of one fixed-size block, first fit, and
//! merges freed ranges with their free neighbours. Pure bookkeeping: it
//! never touches the memory itself, so `GpuAllocator` uses one per block.

const std = @import("std");

/// Owns its free list; free with `deinit`. One thread at a time.
pub const RangeAllocator = @This();

/// A free stretch of the block, in bytes.
const Range = struct {
    offset: u64,
    size: u64,
};

gpa: std.mem.Allocator,
size: u64,
/// Sorted by offset; neighbours never touch (they are merged).
free_ranges: std.ArrayList(Range),

/// A block of `size` bytes, all free.
pub fn init(gpa: std.mem.Allocator, size: u64) std.mem.Allocator.Error!RangeAllocator {
    var free_ranges: std.ArrayList(Range) = .empty;
    try free_ranges.append(gpa, .{ .offset = 0, .size = size });
    return .{ .gpa = gpa, .size = size, .free_ranges = free_ranges };
}

/// Frees the free list.
pub fn deinit(ranges: *RangeAllocator) void {
    ranges.free_ranges.deinit(ranges.gpa);
}

/// The offset of a free range of `size` bytes aligned to `alignment` (a
/// power of two), or null when no free range is big enough. Errors only
/// when the free list cannot grow.
pub fn alloc(ranges: *RangeAllocator, size: u64, alignment: u64) std.mem.Allocator.Error!?u64 {
    std.debug.assert(size > 0 and std.math.isPowerOfTwo(alignment));
    for (ranges.free_ranges.items, 0..) |range, i| {
        const start = std.mem.alignForward(u64, range.offset, alignment);
        const end = start + size;
        if (end > range.offset + range.size) continue;

        const before: Range = .{ .offset = range.offset, .size = start - range.offset };
        const after: Range = .{ .offset = end, .size = range.offset + range.size - end };
        if (before.size > 0 and after.size > 0) {
            // Reserve first, so a failed insert leaves the list unchanged.
            try ranges.free_ranges.ensureUnusedCapacity(ranges.gpa, 1);
            ranges.free_ranges.items[i] = before;
            ranges.free_ranges.insertAssumeCapacity(i + 1, after);
        } else if (before.size > 0) {
            ranges.free_ranges.items[i] = before;
        } else if (after.size > 0) {
            ranges.free_ranges.items[i] = after;
        } else {
            _ = ranges.free_ranges.orderedRemove(i);
        }
        return start;
    }
    return null;
}

/// Returns a range from `alloc` (same offset and size) to the free list.
pub fn free(ranges: *RangeAllocator, offset: u64, size: u64) std.mem.Allocator.Error!void {
    const items = ranges.free_ranges.items;
    const i = for (items, 0..) |range, i| {
        if (range.offset > offset) break i;
    } else items.len;
    std.debug.assert(i == 0 or items[i - 1].offset + items[i - 1].size <= offset);
    std.debug.assert(i == items.len or offset + size <= items[i].offset);

    const joins_before = i > 0 and items[i - 1].offset + items[i - 1].size == offset;
    const joins_after = i < items.len and offset + size == items[i].offset;
    if (joins_before and joins_after) {
        items[i - 1].size += size + items[i].size;
        _ = ranges.free_ranges.orderedRemove(i);
    } else if (joins_before) {
        items[i - 1].size += size;
    } else if (joins_after) {
        items[i].offset = offset;
        items[i].size += size;
    } else {
        try ranges.free_ranges.insert(ranges.gpa, i, .{ .offset = offset, .size = size });
    }
}

/// Whether nothing is allocated.
pub fn isEmpty(ranges: *const RangeAllocator) bool {
    const items = ranges.free_ranges.items;
    return items.len == 1 and items[0].size == ranges.size;
}

const testing = std.testing;

test "allocations split the block in order and fail once it is full" {
    var ranges = try RangeAllocator.init(testing.allocator, 100);
    defer ranges.deinit();
    try testing.expectEqual(@as(?u64, 0), try ranges.alloc(40, 1));
    try testing.expectEqual(@as(?u64, 40), try ranges.alloc(40, 1));
    try testing.expectEqual(@as(?u64, null), try ranges.alloc(30, 1));
    try testing.expectEqual(@as(?u64, 80), try ranges.alloc(20, 1));
    try testing.expectEqual(@as(usize, 0), ranges.free_ranges.items.len);
    try testing.expectEqual(@as(?u64, null), try ranges.alloc(1, 1));
}

test "alignment padding stays free and is reused by smaller allocations" {
    var ranges = try RangeAllocator.init(testing.allocator, 256);
    defer ranges.deinit();
    try testing.expectEqual(@as(?u64, 0), try ranges.alloc(10, 1));
    try testing.expectEqual(@as(?u64, 64), try ranges.alloc(16, 64));
    try testing.expectEqual(@as(?u64, 10), try ranges.alloc(54, 1));
    try testing.expectEqual(@as(?u64, 80), try ranges.alloc(1, 1));
}

test "freeing merges with free neighbours on either side" {
    var ranges = try RangeAllocator.init(testing.allocator, 30);
    defer ranges.deinit();
    const a = (try ranges.alloc(10, 1)).?;
    const b = (try ranges.alloc(10, 1)).?;
    const c = (try ranges.alloc(10, 1)).?;

    try ranges.free(a, 10);
    try ranges.free(c, 10);
    try testing.expectEqual(@as(usize, 2), ranges.free_ranges.items.len);
    try ranges.free(b, 10);
    try testing.expectEqual(@as(usize, 1), ranges.free_ranges.items.len);
    try testing.expect(ranges.isEmpty());
    try testing.expectEqual(@as(?u64, 0), try ranges.alloc(30, 1));
}

test "freeing in any order restores the whole block" {
    var ranges = try RangeAllocator.init(testing.allocator, 1024);
    defer ranges.deinit();
    var offsets: [8]u64 = undefined;
    for (&offsets, 0..) |*offset, i| offset.* = (try ranges.alloc(16 + i, 32)).?;
    try testing.expect(!ranges.isEmpty());
    for ([_]usize{ 3, 0, 7, 5, 1, 6, 2, 4 }) |i| try ranges.free(offsets[i], 16 + i);
    try testing.expect(ranges.isEmpty());
}

test "a freed gap is found by first fit before the tail" {
    var ranges = try RangeAllocator.init(testing.allocator, 100);
    defer ranges.deinit();
    _ = try ranges.alloc(20, 1);
    const middle = (try ranges.alloc(20, 1)).?;
    _ = try ranges.alloc(20, 1);
    try ranges.free(middle, 20);
    try testing.expectEqual(@as(?u64, 20), try ranges.alloc(15, 1));
    try testing.expectEqual(@as(?u64, 35), try ranges.alloc(5, 1));
    try testing.expectEqual(@as(?u64, 60), try ranges.alloc(5, 1));
}
