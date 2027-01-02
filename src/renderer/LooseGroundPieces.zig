//! Which pieces of a `LooseGroundSkin` a scene draws of its `LooseGround`, and how coarse, and where the tiles are that
//! something was pressed into. No Vulkan.

const std = @import("std");
const core = @import("core");
const Frustum = @import("Frustum.zig");
const LooseGround = @import("LooseGround.zig");
const LooseGroundSkin = @import("LooseGroundSkin.zig");
const LooseGroundTiles = @import("LooseGroundTiles.zig");

const Vec3 = core.math.Vec3;

/// Free with `deinit`. Main thread only.
pub const LooseGroundPieces = @This();

/// How many times as high as it lies it can be piled up, about.
const rise_most = LooseGround.share_most;
/// Farther than this, m, nothing is looked at from below.
const under_reach = 60;

pub const Seen = struct {
    piece: u32,
    level: u3,
    is_pressed: bool,
    /// Whether its triangles are divided into finer ones where anything was pressed in.
    is_finer: bool,
    /// Whether it may be seen from below, through its floor.
    is_over: bool,
    /// Whether the backs of its edges may be seen, through a tunnel.
    is_opened: bool,
};

const Near = struct {
    piece: u32,
    distance: f32,

    /// How far apart those are that come in any order, m, and how many times that all beyond are.
    const bin_size = 0.5;
    const bins = 256;

    fn bin(near: Near) usize {
        return @intFromFloat(@min(near.distance / bin_size, bins - 1));
    }
};

gpa: std.mem.Allocator,
/// What the last `select` found, the nearest about first.
seen: std.ArrayList(Seen) = .empty,
/// For each sheet with tiles, the slot of its coarse one and those of its fine ones, row by row.
slots: std.ArrayList(u32) = .empty,
/// By sheet, where its own start among `slots`, or `LooseGroundTiles.none`.
slots_by_sheet: std.ArrayList(u32) = .empty,
/// By piece, whether anything was pressed into any of its sheets.
is_pressed: std.ArrayList(bool) = .empty,
/// The same of whether one may see into any of them.
is_opened: std.ArrayList(bool) = .empty,
/// Reused to go over the pieces from about the nearest: as found, and in that order.
found: std.ArrayList(Near) = .empty,
near: std.ArrayList(Near) = .empty,

pub fn deinit(pieces: *LooseGroundPieces) void {
    pieces.seen.deinit(pieces.gpa);
    pieces.slots.deinit(pieces.gpa);
    pieces.slots_by_sheet.deinit(pieces.gpa);
    pieces.is_pressed.deinit(pieces.gpa);
    pieces.is_opened.deinit(pieces.gpa);
    pieces.found.deinit(pieces.gpa);
    pieces.near.deinit(pieces.gpa);
}

/// Lists those of `all` that `frustum` may see from `eye`, the ground lying up to `depth` deep, m. `by_sheet` is as
/// `LooseGroundSkin.by_sheet`, and `fine_parts` as `LooseGround.fine_parts`.
/// `is_opened` is as `LooseGroundTunnels.is_opened`.
pub fn select(pieces: *LooseGroundPieces, all: []const LooseGroundSkin.Piece, by_sheet: []const u32, fine_parts: u32, depth: f32, tiles: *const LooseGroundTiles, is_opened: []const bool, frustum: Frustum, eye: Vec3) std.mem.Allocator.Error!void {
    try pieces.findTiles(all.len, by_sheet, fine_parts, tiles, is_opened);
    pieces.found.clearRetainingCapacity();
    for (all, 0..) |*piece, i| {
        if (frustum.intersects(boxAt(piece, depth))) try pieces.found.append(pieces.gpa, .{ .piece = @intCast(i), .distance = piece.awayFrom(eye) });
    }
    try pieces.order();
    pieces.seen.clearRetainingCapacity();
    try pieces.seen.ensureTotalCapacity(pieces.gpa, pieces.near.items.len);
    for (pieces.near.items) |near| {
        const piece = &all[near.piece];
        const is_pressed = pieces.is_pressed.items[near.piece];
        pieces.seen.appendAssumeCapacity(.{
            .piece = near.piece,
            .level = piece.levelFrom(eye, is_pressed),
            .is_pressed = is_pressed,
            .is_finer = is_pressed and near.distance < LooseGroundSkin.finer_reach,
            .is_over = eye.y < piece.box.max.y and near.distance < under_reach,
            .is_opened = pieces.is_opened.items[near.piece],
        });
    }
}

const wraps = LooseGround.skin_wraps_most;

/// Holds all of `piece` wherever its corners are put, the ground lying up to `depth` deep, m.
pub fn boxAt(piece: *const LooseGroundSkin.Piece, depth: f32) core.math.Aabb {
    return .{
        .min = piece.box.min.sub(.{ .x = wraps, .y = wraps, .z = wraps }),
        .max = piece.box.max.add(.{ .x = wraps, .y = rise_most * depth, .z = wraps }),
    };
}

/// Fills `slots`, `slots_by_sheet`, `is_pressed`, and `is_opened`.
fn findTiles(pieces: *LooseGroundPieces, piece_count: usize, by_sheet: []const u32, fine_parts: u32, tiles: *const LooseGroundTiles, is_opened: []const bool) std.mem.Allocator.Error!void {
    pieces.slots.clearRetainingCapacity();
    try pieces.slots_by_sheet.resize(pieces.gpa, by_sheet.len);
    @memset(pieces.slots_by_sheet.items, LooseGroundTiles.none);
    try pieces.is_pressed.resize(pieces.gpa, piece_count);
    @memset(pieces.is_pressed.items, false);
    try pieces.is_opened.resize(pieces.gpa, piece_count);
    @memset(pieces.is_opened.items, false);
    for (by_sheet, 0..) |piece, i| {
        if (piece != LooseGroundSkin.none and is_opened[i]) pieces.is_opened.items[piece] = true;
        const sheet: u32 = @intCast(i);
        const coarse = tiles.slotOf(sheet, null);
        if (coarse == LooseGroundTiles.none) continue;
        if (piece != LooseGroundSkin.none) pieces.is_pressed.items[piece] = true;
        pieces.slots_by_sheet.items[sheet] = @intCast(pieces.slots.items.len);
        try pieces.slots.append(pieces.gpa, coarse);
        for (0..fine_parts * fine_parts) |part| try pieces.slots.append(pieces.gpa, tiles.slotOf(sheet, part));
    }
}

/// Fills `near` from `found`. In bins, as sorting thousands takes half of the time of all this.
fn order(pieces: *LooseGroundPieces) std.mem.Allocator.Error!void {
    try pieces.near.resize(pieces.gpa, pieces.found.items.len);
    var ends: [Near.bins]usize = @splat(0);
    for (pieces.found.items) |near| ends[near.bin()] += 1;
    var total: usize = 0;
    for (&ends) |*end| {
        const start = total;
        total += end.*;
        end.* = start;
    }
    for (pieces.found.items) |near| {
        const at = &ends[near.bin()];
        pieces.near.items[at.*] = near;
        at.* += 1;
    }
}

const testing = std.testing;

/// Sees everything.
const open: Frustum = .{ .planes = @splat(.{ .normal = .{ .x = 0, .y = 1, .z = 0 }, .d = 1e6 }) };

/// A row of sheets with a piece each, 1.28 m long, along x at the height 0, and one right under the first at -3 m that
/// has none.
const Scene = struct {
    sheets: [count + 1]LooseGround.Sheet,
    samples: []LooseGround.Sample,
    outlines: [count + 1]LooseGround.Outline = @splat(.{ .low = 0, .high = 0 }),
    pieces: [count]LooseGroundSkin.Piece = undefined,
    by_sheet: [count + 1]u32 = undefined,

    const count = 40;

    fn init() !Scene {
        const samples = try testing.allocator.alloc(LooseGround.Sample, (count + 1) * LooseGround.samples_per_sheet);
        @memset(samples, .{ .height = 0, .inside = 5, .inside_other = 5, .light = .{ 0, 0 } });
        var scene: Scene = .{ .sheets = undefined, .samples = samples };
        for (&scene.pieces, scene.sheets[0..count], scene.by_sheet[0..count], 0..) |*piece, *sheet, *of, i| {
            const x = 1.28 * @as(f32, @floatFromInt(i));
            sheet.* = .{ .at = .{ @intCast(i), 0 }, .base = 0 };
            piece.* = .{ .first_vertex = 0, .vertex_count = 0, .box = .{ .min = .{ .x = x, .y = 0, .z = 0 }, .max = .{ .x = x + 1.28, .y = 0, .z = 1.28 } }, .levels = undefined };
            of.* = @intCast(i);
        }
        scene.sheets[count] = .{ .at = .{ 0, 0 }, .base = -3 };
        scene.by_sheet[count] = LooseGroundSkin.none;
        return scene;
    }

    fn ground(scene: *const Scene) LooseGround {
        return .{ .origin = .{ 0, 0 }, .sheets = &scene.sheets, .samples = scene.samples, .outlines = &scene.outlines };
    }
};

test "pieces come from the nearest on, coarser the farther they are, and finer where anything was pressed in" {
    const scene: Scene = try .init();
    defer testing.allocator.free(scene.samples);
    const ground = scene.ground();
    var tiles: LooseGroundTiles = try .init(testing.allocator, ground);
    defer tiles.deinit();
    var pieces: LooseGroundPieces = .{ .gpa = testing.allocator };
    defer pieces.deinit();
    const eye: Vec3 = .{ .x = 0.6, .y = 1.7, .z = 0.6 };
    const press: LooseGround.Press = .{ .at = .{ .x = 1.28 * 6.5, .y = 0, .z = 0.6 }, .half_width = 0.1, .half_length = 0.1, .share = 1 };
    var is_opened: [Scene.count + 1]bool = @splat(false);
    is_opened[9] = true;
    try tiles.plan(&.{press}, &.{0}, .{ .eye = eye, .steps = 0, .seconds = 1 });
    try pieces.select(&scene.pieces, &scene.by_sheet, ground.fine_parts, 0.2, &tiles, &is_opened, open, eye);
    try testing.expectEqual(Scene.count, pieces.seen.items.len);
    for (pieces.seen.items, 0..) |seen, i| {
        try testing.expectEqual(i, seen.piece);
        try testing.expectEqual(i == 6, seen.is_pressed);
        try testing.expectEqual(i == 6, seen.is_finer);
        try testing.expect(!seen.is_over);
        try testing.expectEqual(i == 9, seen.is_opened);
        if (i > 0 and i != 6 and i != 7) try testing.expect(seen.level >= pieces.seen.items[i - 1].level);
    }
    try testing.expect(pieces.seen.items[6].level < pieces.seen.items[7].level);
    // Only that sheet has slots, a coarse one and those of its parts.
    for (pieces.slots_by_sheet.items, 0..) |first, sheet| try testing.expectEqual(@as(u32, if (sheet == 6) 0 else LooseGroundTiles.none), first);
    try testing.expectEqual(1 + ground.fine_parts * ground.fine_parts, pieces.slots.items.len);
    try testing.expect(pieces.slots.items[0] != LooseGroundTiles.none);
}

test "pieces are only looked at from below by an eye under them" {
    const scene: Scene = try .init();
    defer testing.allocator.free(scene.samples);
    const ground = scene.ground();
    var tiles: LooseGroundTiles = try .init(testing.allocator, ground);
    defer tiles.deinit();
    var pieces: LooseGroundPieces = .{ .gpa = testing.allocator };
    defer pieces.deinit();
    for ([_]f32{ 1.7, -1.7 }) |height| {
        try pieces.select(scene.pieces[0..3], scene.by_sheet[0..3], ground.fine_parts, 0.2, &tiles, &@as([Scene.count + 1]bool, @splat(false)), open, .{ .x = 0.6, .y = height, .z = 0.6 });
        for (pieces.seen.items) |seen| try testing.expectEqual(height < 0, seen.is_over);
    }
}

test "those far off are in order but for about as far ones" {
    var pieces: LooseGroundPieces = .{ .gpa = testing.allocator };
    defer pieces.deinit();
    var prng: std.Random.DefaultPrng = .init(3);
    for (0..2000) |i| try pieces.found.append(testing.allocator, .{ .piece = @intCast(i), .distance = 200 * prng.random().float(f32) });
    try pieces.order();
    var found: std.StaticBitSet(2000) = .empty;
    var farthest: f32 = 0;
    for (pieces.near.items) |near| {
        found.set(near.piece);
        try testing.expect(near.distance > @min(farthest, Near.bin_size * (Near.bins - 1)) - Near.bin_size);
        farthest = @max(farthest, near.distance);
    }
    try testing.expectEqual(2000, found.count());
}
