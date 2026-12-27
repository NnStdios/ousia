//! What a `LooseGround` is rounded off with at the ledges its floors end at:
//! a strip for each `LooseGround.Ledge`, laid over the patches of
//! `LooseGroundPatches`, which only know the floor's end as well as their
//! corners hit it. A strip is where the ledge is however far away it is seen
//! from; only how many pieces it is cut into changes. No Vulkan.

const std = @import("std");
const core = @import("core");
const LooseGround = @import("LooseGround.zig");
const LooseGroundTiles = @import("LooseGroundTiles.zig");

const Vec3 = core.math.Vec3;

/// Free with `deinit`. Main thread only.
pub const LooseGroundLedges = @This();

/// How finely a strip is cut.
pub const Level = struct {
    /// Pieces along the ledge, and across what is rounded off.
    columns: u32,
    rows: u32,
    /// How far from the camera it goes, m, and where something was pressed in.
    reach: f32,
    reach_touched: f32,

    pub fn cornersAcross(level: Level) u32 {
        return level.rows + 1 + rows_down;
    }

    pub fn cornerCount(level: Level) u32 {
        return (level.columns + 1) * level.cornersAcross();
    }

    pub fn indexCount(level: Level) u32 {
        return level.columns * (level.rows + rows_down) * 6;
    }
};

/// More at the end, hanging down over the ledge and back under.
const rows_down = 2;

/// Must match `ledge_columns` and `ledge_rows` in `shaders/loose_ground_draw.slang`.
pub const levels = [_]Level{
    .{ .columns = 8, .rows = 20, .reach = 0, .reach_touched = 2.5 },
    .{ .columns = 3, .rows = 10, .reach = 2.5, .reach_touched = 6 },
    .{ .columns = 1, .rows = 6, .reach = 12, .reach_touched = 14 },
    // What a strip adds is less than a pixel past this.
    .{ .columns = 1, .rows = 3, .reach = 60, .reach_touched = 60 },
};

/// The corners of a level start at this many times its number and one more, which
/// tells them from a patch's. Must match `ledge_corners` in `shaders/loose_ground_draw.slang`.
pub const corners_apart = 4096;

/// The corners of the triangles of all levels, one after the other.
pub const indices = made: {
    @setEvalBranchQuota(20000);
    var total: usize = 0;
    for (levels) |level| total += level.indexCount();
    var all: [total]u16 = undefined;
    var at: usize = 0;
    for (levels) |level| for (0..level.columns) |column| for (0..level.rows + rows_down) |row| {
        const across = level.cornersAcross();
        const first = column * across + row;
        // As a patch's, with the ledge going to the right and rows down.
        for ([_]usize{ first, first + 1, first + across, first + across, first + 1, first + across + 1 }) |corner| {
            all[at] = @intCast(corner);
            at += 1;
        }
    };
    break :made all;
};

/// One to draw; must match `LooseStrip` in `shaders/loose_ground.slang`.
pub const Strip = extern struct {
    ledge: u32,
    sheet: u32,
    /// As `LooseGroundPatches.Patch` has them.
    slots: u32,
};

gpa: std.mem.Allocator,
by_level: [levels.len]std.ArrayList(Strip) = @splat(.empty),

pub fn deinit(ledges: *LooseGroundLedges) void {
    for (&ledges.by_level) |*list| list.deinit(ledges.gpa);
}

pub fn clear(ledges: *LooseGroundLedges) void {
    for (&ledges.by_level) |*list| list.clearRetainingCapacity();
}

/// Lists those of the sheet `index`, `distance` from `eye`.
pub fn add(ledges: *LooseGroundLedges, ground: *const LooseGround, tiles: *const LooseGroundTiles, eye: Vec3, index: u32, distance: f32, slots: u32) std.mem.Allocator.Error!void {
    if (distance > levels[levels.len - 1].reach) return;
    const sheet = &ground.sheets[index];
    const corner = ground.cornerOf(sheet);
    for (ground.ledges[sheet.first_ledge..][0..sheet.ledge_count], sheet.first_ledge..) |*ledge, number| {
        const from: Vec3 = .{ .x = corner[0] + ledge.from[0] - eye.x, .y = sheet.base - eye.y, .z = corner[1] + ledge.from[1] - eye.z };
        const away = @max(from.length(), distance);
        const level = levelAt(away, slots != LooseGroundTiles.none and away < levels[1].reach_touched and isTouched(tiles, index, ledge)) orelse continue;
        try ledges.by_level[level].append(ledges.gpa, .{ .ledge = @intCast(number), .sheet = index, .slots = slots });
    }
}

fn levelAt(away: f32, touched: bool) ?usize {
    for (levels, 0..) |level, i| if (away < if (touched) level.reach_touched else level.reach) return i;
    return null;
}

fn isTouched(tiles: *const LooseGroundTiles, sheet: u32, ledge: *const LooseGround.Ledge) bool {
    var low = ledge.from;
    var high = ledge.from;
    for ([_][2]f32{ ledge.to, inside(ledge.from, ledge.inward_from, ledge.room[0]), inside(ledge.to, ledge.inward_to, ledge.room[1]) }) |at| {
        for (&low, &high, at) |*least, *most, value| {
            least.* = @min(least.*, value);
            most.* = @max(most.*, value);
        }
    }
    return tiles.isTouched(sheet, low, high);
}

fn inside(at: [2]f32, inward: [2]f32, room: f32) [2]f32 {
    return .{ at[0] + inward[0] * room, at[1] + inward[1] * room };
}

const testing = std.testing;

test "strips are cut finer nearer by, and all their triangles face up" {
    try testing.expectEqual(1, levelAt(1, false).?);
    try testing.expectEqual(0, levelAt(1, true).?);
    try testing.expectEqual(levels.len - 1, levelAt(50, false).?);
    try testing.expectEqual(null, levelAt(100, true));
    var at: usize = 0;
    for (levels) |level| {
        const across = level.cornersAcross();
        try testing.expect(level.cornerCount() <= corners_apart);
        for (0..level.indexCount() / 3) |_| {
            var corners: [3][2]i32 = undefined;
            // Along the ledge to the right, and out of the floor down, as seen from above.
            for (&corners, indices[at..][0..3]) |*corner, index| corner.* = .{ @intCast(index / across), @intCast(index % across) };
            at += 3;
            const b = [2]i32{ corners[1][0] - corners[0][0], corners[1][1] - corners[0][1] };
            const c = [2]i32{ corners[2][0] - corners[0][0], corners[2][1] - corners[0][1] };
            try testing.expectEqual(1, b[1] * c[0] - b[0] * c[1]);
        }
    }
    try testing.expectEqual(indices.len, at);
}
