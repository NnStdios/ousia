//! Which tiles of a `LooseGround`'s cells have work to do: a window of tiles
//! that may follow the camera, each kept in the same place of a grid that
//! wraps around, so moving the window touches only the tiles that enter it.
//! A tile at rest is in no list. No Vulkan.

const std = @import("std");
const LooseGround = @import("LooseGround.zig");

const Press = LooseGround.Press;

/// Free with `deinit`. Main thread only.
pub const LooseGroundTiles = @This();

/// Cells along each side of a tile. Must match `tile_cells` in `shaders/loose_ground_sim.slang`.
pub const tile_cells = 32;
/// How many steps a tile goes on sliding after something was pressed into it or beside it.
const settle_steps = 60;

/// One tile of a list for the GPU; must match `Job` in `shaders/loose_ground_sim.slang`.
pub const Job = extern struct {
    /// Counted from the ground's corner.
    tile: [2]i32,
    /// Its presses among the plan's.
    first_press: u32 = 0,
    press_count: u32 = 0,
    /// 1 to empty it first.
    reset: u32 = 0,
    /// A bit per tile around it that slides too, by `neighbors`.
    sliding: u32 = 0,
    padding: [2]u32 = @splat(0),
};

/// The tiles around one, in the order of `Job.sliding`'s bits. Must match `neighbors` in `shaders/loose_ground_sim.slang`.
const neighbors = [_][2]i32{ .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ -1, 0 }, .{ 1, 0 }, .{ -1, 1 }, .{ 0, 1 }, .{ 1, 1 } };

const Tile = struct {
    /// Everything pressed into it has to be pressed in again.
    stale: bool = true,
    /// Something was pressed into it since it was last stale.
    touched: bool = false,
    /// How many more steps it slides.
    steps: u8 = 0,
    /// Its place in `stamped` while planning.
    job: u32 = no_job,

    const no_job = std.math.maxInt(u32);
};

gpa: std.mem.Allocator,
/// Of a tile, m.
tile_size: f32,
/// Tiles along x and z.
count: [2]u32,
/// The window's first tile.
first: [2]i32 = .{ 0, 0 },
/// By their place in the grid.
tiles: []Tile,
/// What the last `plan` found: the tiles to press into, those that slide,
/// and those whose picture changed.
stamped: std.ArrayList(Job) = .empty,
sliding: std.ArrayList(Job) = .empty,
changed: std.ArrayList(Job) = .empty,
/// Indices of presses, which `Job.first_press` is an index into.
press_indices: std.ArrayList(u32) = .empty,

/// A window of `count` tiles, all of them stale.
pub fn init(gpa: std.mem.Allocator, cell_size: f32, count: [2]u32) std.mem.Allocator.Error!LooseGroundTiles {
    const tiles = try gpa.alloc(Tile, @as(usize, count[0]) * count[1]);
    @memset(tiles, .{});
    return .{ .gpa = gpa, .tile_size = cell_size * tile_cells, .count = count, .tiles = tiles };
}

pub fn deinit(tiles: *LooseGroundTiles) void {
    tiles.stamped.deinit(tiles.gpa);
    tiles.sliding.deinit(tiles.gpa);
    tiles.changed.deinit(tiles.gpa);
    tiles.press_indices.deinit(tiles.gpa);
    tiles.gpa.free(tiles.tiles);
}

/// Puts the middle of the window at `at`, m from the ground's corner. The tiles that enter are stale.
pub fn moveTo(tiles: *LooseGroundTiles, at: [2]f32) void {
    var first: [2]i32 = undefined;
    for (&first, at, tiles.count) |*to, along, count| to.* = tiles.tileAt(along) - @as(i32, @intCast(count / 2));
    if (std.meta.eql(first, tiles.first)) return;
    const old = tiles.first;
    tiles.first = first;
    var z = first[1];
    while (z < first[1] + @as(i32, @intCast(tiles.count[1]))) : (z += 1) {
        var x = first[0];
        while (x < first[0] + @as(i32, @intCast(tiles.count[0]))) : (x += 1) {
            if (!isIn(old, tiles.count, .{ x, z })) tiles.tiles[tiles.slotOf(.{ x, z })] = .{};
        }
    }
}

/// Has all tiles emptied and pressed into again.
pub fn restart(tiles: *LooseGroundTiles) void {
    @memset(tiles.tiles, .{});
}

/// Has the tiles anything was pressed into pressed into again, as when it lies deeper.
pub fn refresh(tiles: *LooseGroundTiles) void {
    for (tiles.tiles) |*tile| if (tile.touched) {
        tile.stale = true;
    };
}

/// Whether anything was pressed in between `low` and `high`, m from the ground's corner.
pub fn anyTouched(tiles: *const LooseGroundTiles, low: [2]f32, high: [2]f32) bool {
    var from: [2]i32 = undefined;
    var to: [2]i32 = undefined;
    for (0..2) |axis| {
        from[axis] = @max(tiles.tileAt(low[axis]), tiles.first[axis]);
        to[axis] = @min(tiles.tileAt(high[axis]), tiles.first[axis] + @as(i32, @intCast(tiles.count[axis])) - 1);
    }
    var z = from[1];
    while (z <= to[1]) : (z += 1) {
        var x = from[0];
        while (x <= to[0]) : (x += 1) if (tiles.tiles[tiles.slotOf(.{ x, z })].touched) return true;
    }
    return false;
}

/// Lists the work of a frame of `steps` steps, `presses[new_first..]` having
/// come since the last. Then notes it as done.
pub fn plan(tiles: *LooseGroundTiles, presses: []const Press, new_first: usize, corner: [2]f32, steps: u32) std.mem.Allocator.Error!void {
    const gpa = tiles.gpa;
    for ([_]*std.ArrayList(Job){ &tiles.stamped, &tiles.sliding, &tiles.changed }) |list| {
        list.clearRetainingCapacity();
        try list.ensureTotalCapacity(gpa, tiles.tiles.len);
    }
    tiles.press_indices.clearRetainingCapacity();
    var stale = false;
    for (tiles.tiles, 0..) |*tile, slot| {
        tile.job = Tile.no_job;
        if (!tile.stale) continue;
        stale = true;
        tile.touched = false;
        tile.job = @intCast(tiles.stamped.items.len);
        tiles.stamped.appendAssumeCapacity(.{ .tile = tiles.tileIn(slot), .reset = 1 });
    }
    // Without stale tiles only what is new matters.
    const from = if (stale) 0 else new_first;
    for (presses[from..], from..) |*press, i| {
        var covered = tiles.under(press, corner);
        while (covered.next()) |at| {
            const tile = &tiles.tiles[tiles.slotOf(at)];
            if (!tile.stale and i < new_first) continue;
            if (tile.job == Tile.no_job) {
                tile.job = @intCast(tiles.stamped.items.len);
                tiles.stamped.appendAssumeCapacity(.{ .tile = at });
            }
            tiles.stamped.items[tile.job].press_count += 1;
        }
    }
    var total: u32 = 0;
    for (tiles.stamped.items) |*job| {
        job.first_press = total;
        total += job.press_count;
        job.press_count = 0;
    }
    try tiles.press_indices.resize(gpa, total);
    for (presses[from..], from..) |*press, i| {
        var covered = tiles.under(press, corner);
        while (covered.next()) |at| {
            const tile = &tiles.tiles[tiles.slotOf(at)];
            if (!tile.stale and i < new_first) continue;
            const job = &tiles.stamped.items[tile.job];
            tiles.press_indices.items[job.first_press + job.press_count] = @intCast(i);
            job.press_count += 1;
        }
    }
    for (tiles.stamped.items) |job| if (job.press_count > 0) tiles.wake(job.tile);
    if (steps > 0) for (tiles.tiles, 0..) |*tile, slot| if (tile.steps > 0) {
        tiles.sliding.appendAssumeCapacity(.{ .tile = tiles.tileIn(slot), .sliding = tiles.slidingAround(tiles.tileIn(slot)) });
    };
    tiles.changed.appendSliceAssumeCapacity(tiles.sliding.items);
    for (tiles.stamped.items) |job| {
        const tile = &tiles.tiles[tiles.slotOf(job.tile)];
        if (steps == 0 or tile.steps == 0) tiles.changed.appendAssumeCapacity(job);
        tile.stale = false;
        tile.touched = tile.touched or job.press_count > 0;
    }
    if (steps > 0) for (tiles.tiles) |*tile| {
        tile.steps -|= @intCast(@min(steps, settle_steps));
    };
}

/// Has `at` and the tiles around it slide for a while.
fn wake(tiles: *LooseGroundTiles, at: [2]i32) void {
    tiles.tiles[tiles.slotOf(at)].steps = settle_steps;
    for (neighbors) |to| {
        const beside = [2]i32{ at[0] + to[0], at[1] + to[1] };
        if (isIn(tiles.first, tiles.count, beside)) tiles.tiles[tiles.slotOf(beside)].steps = settle_steps;
    }
}

fn slidingAround(tiles: *const LooseGroundTiles, at: [2]i32) u32 {
    var bits: u32 = 0;
    for (neighbors, 0..) |to, i| {
        const beside = [2]i32{ at[0] + to[0], at[1] + to[1] };
        if (isIn(tiles.first, tiles.count, beside) and tiles.tiles[tiles.slotOf(beside)].steps > 0) bits |= @as(u32, 1) << @intCast(i);
    }
    return bits;
}

/// The tiles of the window that a press reaches.
const Under = struct {
    low: [2]i32,
    high: [2]i32,
    at: [2]i32,

    fn next(under_: *Under) ?[2]i32 {
        if (under_.low[0] > under_.high[0] or under_.at[1] > under_.high[1]) return null;
        const found = under_.at;
        under_.at[0] += 1;
        if (under_.at[0] > under_.high[0]) under_.at = .{ under_.low[0], under_.at[1] + 1 };
        return found;
    }
};

fn under(tiles: *const LooseGroundTiles, press: *const Press, corner: [2]f32) Under {
    const out = press.reachOut();
    var low: [2]i32 = undefined;
    var high: [2]i32 = undefined;
    for (0..2) |axis| {
        low[axis] = @max(tiles.tileAt(press.at[axis] - corner[axis] - out), tiles.first[axis]);
        high[axis] = @min(tiles.tileAt(press.at[axis] - corner[axis] + out), tiles.first[axis] + @as(i32, @intCast(tiles.count[axis])) - 1);
    }
    return .{ .low = low, .high = high, .at = low };
}

fn tileAt(tiles: *const LooseGroundTiles, along: f32) i32 {
    // What is this far off is in no window.
    return @intFromFloat(std.math.clamp(@floor(along / tiles.tile_size), -1 << 20, 1 << 20));
}

fn isIn(first: [2]i32, count: [2]u32, at: [2]i32) bool {
    for (first, count, at) |from, along, i| if (i < from or i >= from + @as(i32, @intCast(along))) return false;
    return true;
}

fn slotOf(tiles: *const LooseGroundTiles, at: [2]i32) usize {
    const x: usize = @intCast(@mod(at[0], @as(i32, @intCast(tiles.count[0]))));
    const z: usize = @intCast(@mod(at[1], @as(i32, @intCast(tiles.count[1]))));
    return z * tiles.count[0] + x;
}

/// The tile of the window kept at `slot`.
fn tileIn(tiles: *const LooseGroundTiles, slot: usize) [2]i32 {
    const place = [2]i32{ @intCast(slot % tiles.count[0]), @intCast(slot / tiles.count[0]) };
    var at: [2]i32 = undefined;
    for (&at, place, tiles.first, tiles.count) |*to, i, first, count| to.* = first + @mod(i - first, @as(i32, @intCast(count)));
    return at;
}

const testing = std.testing;

fn testPress(x: f32, z: f32) Press {
    return .{ .at = .{ x, z }, .half_width = 0.05, .half_length = 0.08, .share = 1 };
}

fn testTiles() !LooseGroundTiles {
    // Tiles of 32 cm, 8 by 8 of them.
    var tiles: LooseGroundTiles = try .init(testing.allocator, 0.01, .{ 8, 8 });
    errdefer tiles.deinit();
    try tiles.plan(&.{}, 0, .{ 0, 0 }, 1);
    try testing.expectEqual(64, tiles.stamped.items.len);
    return tiles;
}

test "at rest there is nothing to do, and a press wakes its tile and those around it for a while" {
    var tiles = try testTiles();
    defer tiles.deinit();
    try tiles.plan(&.{}, 0, .{ 0, 0 }, 1);
    try testing.expectEqual(0, tiles.stamped.items.len + tiles.sliding.items.len + tiles.changed.items.len);
    const presses = [_]Press{testPress(1.12, 1.12)};
    try tiles.plan(&presses, 0, .{ 0, 0 }, 1);
    try testing.expectEqual(1, tiles.stamped.items.len);
    try testing.expectEqual([2]i32{ 3, 3 }, tiles.stamped.items[0].tile);
    try testing.expectEqual(0, tiles.stamped.items[0].reset);
    try testing.expectEqual(9, tiles.sliding.items.len);
    try testing.expectEqual(9, tiles.changed.items.len);
    for (1..settle_steps) |_| {
        try tiles.plan(&presses, 1, .{ 0, 0 }, 1);
        try testing.expectEqual(0, tiles.stamped.items.len);
        try testing.expectEqual(9, tiles.sliding.items.len);
    }
    try tiles.plan(&presses, 1, .{ 0, 0 }, 1);
    try testing.expectEqual(0, tiles.changed.items.len);
}

test "sliding tiles know which of those around them slide, so that none is lost over the edge" {
    var tiles = try testTiles();
    defer tiles.deinit();
    try tiles.plan(&.{testPress(1.12, 1.12)}, 0, .{ 0, 0 }, 1);
    for (tiles.sliding.items) |job| {
        for (neighbors, 0..) |to, i| {
            const beside = [2]i32{ job.tile[0] + to[0], job.tile[1] + to[1] };
            const slides = for (tiles.sliding.items) |other| {
                if (std.meta.eql(other.tile, beside)) break true;
            } else false;
            try testing.expectEqual(slides, job.sliding >> @intCast(i) & 1 != 0);
        }
    }
}

test "a press between steps shows at once and slides from the next" {
    var tiles = try testTiles();
    defer tiles.deinit();
    const presses = [_]Press{testPress(1.12, 1.12)};
    try tiles.plan(&presses, 0, .{ 0, 0 }, 0);
    try testing.expectEqual(1, tiles.stamped.items.len);
    try testing.expectEqual(0, tiles.sliding.items.len);
    try testing.expectEqual(1, tiles.changed.items.len);
    try tiles.plan(&presses, 1, .{ 0, 0 }, 1);
    try testing.expectEqual(9, tiles.sliding.items.len);
}

test "as the window moves only the tiles that enter are made, with every press in them in order" {
    var tiles = try testTiles();
    defer tiles.deinit();
    const presses = [_]Press{ testPress(2.72, 1.12), testPress(1.12, 1.12), testPress(2.73, 1.12) };
    try tiles.plan(&presses, 0, .{ 0, 0 }, 1);
    // From tiles 0..8 to 1..9 along x.
    tiles.moveTo(.{ 5.5 * 0.32, 4.5 * 0.32 });
    try tiles.plan(&presses, 3, .{ 0, 0 }, 1);
    try testing.expectEqual(8, tiles.stamped.items.len);
    for (tiles.stamped.items) |job| {
        try testing.expectEqual(8, job.tile[0]);
        try testing.expectEqual(1, job.reset);
        if (job.tile[1] != 3) {
            try testing.expectEqual(0, job.press_count);
            continue;
        }
        try testing.expectEqualSlices(u32, &.{ 0, 2 }, tiles.press_indices.items[job.first_press..][0..job.press_count]);
    }
}

test "tiles left of and before the corner keep places of their own" {
    var tiles = try testTiles();
    defer tiles.deinit();
    tiles.moveTo(.{ -3, -3 });
    var seen: [64]bool = @splat(false);
    for (0..64) |slot| {
        const at = tiles.tileIn(slot);
        try testing.expect(isIn(tiles.first, tiles.count, at));
        try testing.expectEqual(slot, tiles.slotOf(at));
        const place: usize = @intCast((at[1] - tiles.first[1]) * 8 + at[0] - tiles.first[0]);
        try testing.expect(!seen[place]);
        seen[place] = true;
    }
}

test "when it lies deeper only what was pressed into is pressed into again" {
    var tiles = try testTiles();
    defer tiles.deinit();
    const presses = [_]Press{testPress(1.12, 1.12)};
    try tiles.plan(&presses, 0, .{ 0, 0 }, 1);
    tiles.refresh();
    try tiles.plan(&presses, 1, .{ 0, 0 }, 1);
    try testing.expectEqual(1, tiles.stamped.items.len);
    try testing.expectEqual(1, tiles.stamped.items[0].reset);
    try testing.expectEqual(1, tiles.stamped.items[0].press_count);
}
