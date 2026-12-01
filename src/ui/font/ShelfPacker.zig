//! Packs rectangles into one fixed-size page, row by row: each shelf is a
//! horizontal strip, filled left to right. A rectangle goes on the shelf
//! whose height fits it most tightly, or opens a new shelf below the last.
//! Suits glyphs, which come in a few similar heights per font size.

const std = @import("std");

/// Owns its shelf list; free with `deinit`. One thread at a time.
pub const ShelfPacker = @This();

/// A placed rectangle, in page pixels, origin top-left.
pub const Rect = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
};

const Shelf = struct {
    y: u32,
    height: u32,
    /// Where the next rectangle on this shelf starts.
    used_width: u32,
};

/// New shelves round their height up to this, so glyphs a pixel or two
/// apart in height share one instead of each opening their own.
const shelf_height_step = 4;

gpa: std.mem.Allocator,
width: u32,
height: u32,
/// Empty pixels kept right of and below every rectangle (and at the page's
/// top and left), so filtering never blends neighbours.
padding: u32,
shelves: std.ArrayList(Shelf) = .empty,

/// An empty `width` x `height` page.
pub fn init(gpa: std.mem.Allocator, width: u32, height: u32, padding: u32) ShelfPacker {
    return .{ .gpa = gpa, .width = width, .height = height, .padding = padding };
}

/// Frees the shelf list.
pub fn deinit(packer: *ShelfPacker) void {
    packer.shelves.deinit(packer.gpa);
}

/// Empties the page, keeping its memory.
pub fn reset(packer: *ShelfPacker) void {
    packer.shelves.clearRetainingCapacity();
}

/// A free place for a `width` x `height` rectangle, or null when the page
/// has no room left for it. Sizes of 0 are not packed.
pub fn pack(packer: *ShelfPacker, width: u32, height: u32) std.mem.Allocator.Error!?Rect {
    std.debug.assert(width > 0 and height > 0);
    const padded_width = width + packer.padding;
    if (padded_width > packer.width - packer.padding) return null;

    var best: ?*Shelf = null;
    for (packer.shelves.items) |*shelf| {
        if (shelf.height < height or packer.width - shelf.used_width < padded_width) continue;
        if (best == null or shelf.height < best.?.height) best = shelf;
    }
    const shelf = best orelse try packer.openShelf(height) orelse return null;
    const rect: Rect = .{ .x = shelf.used_width, .y = shelf.y, .width = width, .height = height };
    shelf.used_width += padded_width;
    return rect;
}

fn openShelf(packer: *ShelfPacker, height: u32) std.mem.Allocator.Error!?*Shelf {
    const top = if (packer.shelves.getLastOrNull()) |last| last.y + last.height + packer.padding else packer.padding;
    const free = packer.height - @min(packer.height, top);
    if (height + packer.padding > free) return null;
    const shelf_height = @min(std.mem.alignForward(u32, height, shelf_height_step), free - packer.padding);
    try packer.shelves.append(packer.gpa, .{ .y = top, .height = shelf_height, .used_width = packer.padding });
    return &packer.shelves.items[packer.shelves.items.len - 1];
}

const testing = std.testing;

fn expectApart(a: Rect, b: Rect, padding: u32) !void {
    const apart = a.x + a.width + padding <= b.x or b.x + b.width + padding <= a.x or
        a.y + a.height + padding <= b.y or b.y + b.height + padding <= a.y;
    try testing.expect(apart);
}

test "packed rectangles never overlap, keep their padding, and stay on the page" {
    var packer: ShelfPacker = .init(testing.allocator, 128, 128, 1);
    defer packer.deinit();
    var placed: std.ArrayList(Rect) = .empty;
    defer placed.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    while (true) {
        const rect = try packer.pack(random.intRangeAtMost(u32, 1, 20), random.intRangeAtMost(u32, 1, 20)) orelse break;
        try testing.expect(rect.x >= 1 and rect.y >= 1);
        try testing.expect(rect.x + rect.width + 1 <= 128 and rect.y + rect.height + 1 <= 128);
        for (placed.items) |other| try expectApart(rect, other, 1);
        try placed.append(testing.allocator, rect);
    }
    try testing.expect(placed.items.len > 20);
}

test "a full page refuses, and reset makes room again" {
    var packer: ShelfPacker = .init(testing.allocator, 19, 19, 1);
    defer packer.deinit();
    var count: usize = 0;
    while (try packer.pack(7, 8)) |_| count += 1;
    // Each needs 8 pixels across and 9 down with padding, after the page's leading 1: two per row, two rows.
    try testing.expectEqual(@as(usize, 4), count);
    try testing.expectEqual(@as(?Rect, null), try packer.pack(2, 2));
    packer.reset();
    try testing.expectEqual(@as(?Rect, .{ .x = 1, .y = 1, .width = 7, .height = 8 }), try packer.pack(7, 8));
}

test "rectangles larger than the page are refused" {
    var packer: ShelfPacker = .init(testing.allocator, 16, 16, 1);
    defer packer.deinit();
    try testing.expectEqual(@as(?Rect, null), try packer.pack(15, 1));
    try testing.expectEqual(@as(?Rect, null), try packer.pack(1, 15));
    try testing.expect(try packer.pack(14, 14) != null);
}

test "a rectangle goes on the tightest shelf that fits" {
    var packer: ShelfPacker = .init(testing.allocator, 64, 64, 0);
    defer packer.deinit();
    const tall = (try packer.pack(60, 16)).?;
    const short = (try packer.pack(60, 4)).?;
    try testing.expect(short.y != tall.y);
    try testing.expectEqual(short.y, (try packer.pack(4, 3)).?.y);
    try testing.expectEqual(tall.y, (try packer.pack(4, 10)).?.y);
}
