//! The mesh a `LooseGround` is drawn with: square patches of its sheets, of
//! as many squares each, larger the farther they are, whose corners move onto
//! those of the next larger before that takes over, so nothing pops (Strugar,
//! "Continuous Distance-Dependent Level of Detail", 2010). Finer where
//! something was pressed in and where a floor bends or ends, as only those have
//! more shape than slopes show. A strip hanging down round each closes the
//! seams between patches of different kinds. No Vulkan.

const std = @import("std");
const core = @import("core");
const Frustum = @import("Frustum.zig");
const LooseGround = @import("LooseGround.zig");
const LooseGroundOutline = @import("LooseGroundOutline.zig");
const LooseGroundPiles = @import("LooseGroundPiles.zig");
const LooseGroundSkin = @import("LooseGroundSkin.zig");
const LooseGroundTiles = @import("LooseGroundTiles.zig");

const Vec3 = core.math.Vec3;

/// Free with `deinit`. Main thread only.
pub const LooseGroundPatches = @This();

/// Squares along each side of a patch, a power of 2. Must match `quads` in `shaders/loose_ground_draw.slang`.
pub const quads = 8;
/// A patch drawn with only every second, fourth, or eighth of its corners is listed apart.
pub const step_count = std.math.log2(quads) + 1;
/// The size of a patch that is a whole sheet with all its corners; the ones below are half as long each.
const whole = 4;
const size_max = whole + step_count - 1;
/// How far from the camera the smallest go, m, before ones twice as long
/// take over, and how many times as far each next size goes. Less than twice, as
/// the ground is seen the flatter the farther it is, and triangles less than
/// a pixel high cost the most.
const reach_min: f32 = 2.2;
const reach_growth: f32 = 1.6;
/// How many times as far they go where nothing was pressed in, and where something was: squares wider
/// than a track cut it in pieces, and then it is gone.
const reach_untouched: f32 = 0.4;
const reach_touched: f32 = 2.4;
/// The share of its reach over which a size's corners move: about all that it is
/// drawn over, so that they do slowly. More would have them start while nearer ones are finer.
const morph_share: f32 = 1 - 1 / reach_growth;
/// How far away a patch may be wrong by 1 m, m: about two pixels of a high picture.
const reach_per_error: f32 = 400;
/// The most of a size's way that may pass before its corners move, for them not to jump.
const morph_latest: f32 = 0.7;

/// One patch; must match `LoosePatch` in `shaders/loose_ground.slang`.
pub const Patch = extern struct {
    sheet: u32,
    /// Where the slots of the sheet's tiles are among `slots`, or `LooseGroundTiles.none`.
    slots: u32,
    /// Its first corner, m from the sheet's.
    corner: [2]f32,
    /// Between two corners, m.
    spacing: f32,
    /// How many corners apart those are that it is drawn with.
    step: u32,
    /// How far from the camera its corners start to move, and are there, m.
    morph_from: f32,
    morph_to: f32,
};

/// One of the squares of a patch, as `rimVertex` in `shaders/loose_ground_draw.slang` reads it.
pub const Rim = packed struct(u32) {
    x: u3,
    z: u3,
    /// Whether it ends there by `Sample.inside_other`.
    by_other: bool,
    /// Which patch of its step, or of all of them.
    patch: u25,
};

gpa: std.mem.Allocator,
/// What the last `select` found, by the step they are drawn with, the nearest about first.
by_step: [step_count]std.ArrayList(Patch) = @splat(.empty),
/// Those of them again that may be seen from below, through their floor.
under: [step_count]std.ArrayList(Patch) = @splat(.empty),
/// By step, the squares of its patches that the ground may end in at a ledge, where it gets a side.
rims: [step_count]std.ArrayList(Rim) = @splat(.empty),
/// For each sheet in those with tiles, the slot of its coarse one and those of
/// its fine ones, row by row.
slots: std.ArrayList(u32) = .empty,
/// By sheet, `Patch.slots`; `LooseGroundTiles.none` for those that are not seen, too.
slots_by_sheet: std.ArrayList(u32) = .empty,
/// Reused to go over the sheets from about the nearest: as found, and in that order.
seen: std.ArrayList(Near) = .empty,
/// The pieces of a `LooseGroundSkin` to draw instead of the sheets that `skin_of` has them for; found with the others.
skinned: std.ArrayList(Skinned) = .empty,
/// By piece, whether it is among those.
is_skinned: std.ArrayList(bool) = .empty,
/// By piece, whether anything was pressed into any of its sheets, seen or not.
is_pressed: std.ArrayList(bool) = .empty,
/// `LooseGroundSkin.by_sheet` and its pieces, or empty. Set both before `select`.
skin_of: []const u32 = &.{},
skin_pieces: []const LooseGroundSkin.Piece = &.{},
/// How what lies there bends. Told of changes and stepped by whoever has the shares; freed here.
piles: LooseGroundPiles = .{},
near: std.ArrayList(Near) = .empty,

pub const Skinned = struct {
    piece: u32,
    level: u3,
    is_pressed: bool,
    /// Whether its triangles are divided into finer ones where anything was pressed in.
    is_finer: bool,
};

const Near = struct {
    sheet: u32,
    distance: f32,

    /// How far apart those are that come in any order, m, and how many times that all beyond are.
    const bin_size = 0.5;
    const bins = 256;

    fn bin(near: Near) usize {
        return @intFromFloat(@min(near.distance / bin_size, bins - 1));
    }
};

pub fn deinit(patches: *LooseGroundPatches) void {
    for (&patches.by_step) |*list| list.deinit(patches.gpa);
    for (&patches.under) |*list| list.deinit(patches.gpa);
    for (&patches.rims) |*list| list.deinit(patches.gpa);
    patches.slots.deinit(patches.gpa);
    patches.slots_by_sheet.deinit(patches.gpa);
    patches.seen.deinit(patches.gpa);
    patches.skinned.deinit(patches.gpa);
    patches.is_skinned.deinit(patches.gpa);
    patches.is_pressed.deinit(patches.gpa);
    patches.near.deinit(patches.gpa);
    patches.piles.deinit(patches.gpa);
}

/// Lists the patches that `frustum` may see from `eye`, the ground lying up to `depth` deep.
pub fn select(patches: *LooseGroundPatches, ground: *const LooseGround, depth: f32, tiles: *const LooseGroundTiles, frustum: Frustum, eye: Vec3) std.mem.Allocator.Error!void {
    for (&patches.by_step) |*list| list.clearRetainingCapacity();
    for (&patches.under) |*list| list.clearRetainingCapacity();
    for (&patches.rims) |*list| list.clearRetainingCapacity();
    patches.skinned.clearRetainingCapacity();
    try patches.is_skinned.resize(patches.gpa, patches.skin_pieces.len);
    @memset(patches.is_skinned.items, false);
    try patches.is_pressed.resize(patches.gpa, patches.skin_pieces.len);
    @memset(patches.is_pressed.items, false);
    for (patches.skin_of, 0..) |skin, sheet| {
        if (skin != LooseGroundSkin.none and tiles.slotOf(@intCast(sheet), null) != LooseGroundTiles.none) patches.is_pressed.items[skin] = true;
    }
    patches.slots.clearRetainingCapacity();
    try patches.slots_by_sheet.resize(patches.gpa, ground.sheets.len);
    @memset(patches.slots_by_sheet.items, LooseGroundTiles.none);
    patches.seen.clearRetainingCapacity();
    const size = ground.sheetSize();
    for (ground.sheets, ground.outlines, 0..) |*sheet, *outline, i| {
        if (outline.covered == 0) continue;
        const corner = ground.cornerOf(sheet);
        const box: core.math.Aabb = .{
            .min = .{ .x = corner[0], .y = outline.low - strip_most, .z = corner[1] },
            .max = .{ .x = corner[0] + size, .y = outline.high + rise_most * depth, .z = corner[1] + size },
        };
        if (!frustum.intersects(box)) continue;
        try patches.seen.append(patches.gpa, .{ .sheet = @intCast(i), .distance = distanceTo(box, eye) });
    }
    try patches.order();
    for (patches.near.items) |near| try patches.add(ground, depth, tiles, frustum, eye, near);
}

/// Fills `near` from `seen`. In bins, as sorting thousands took half of the time of all this.
fn order(patches: *LooseGroundPatches) std.mem.Allocator.Error!void {
    try patches.near.resize(patches.gpa, patches.seen.items.len);
    var ends: [Near.bins]usize = @splat(0);
    for (patches.seen.items) |near| ends[near.bin()] += 1;
    var total: usize = 0;
    for (&ends) |*end| {
        const start = total;
        total += end.*;
        end.* = start;
    }
    for (patches.seen.items) |near| {
        const at = &ends[near.bin()];
        patches.near.items[at.*] = near;
        at.* += 1;
    }
}

/// How many times as high as it lies it can be piled up, about.
const rise_most = 2;
/// How far the strips hang down at most, m.
const strip_most = 0.4;
/// Farther than this, m, nothing is looked at from below.
const under_reach = 60;

fn add(patches: *LooseGroundPatches, ground: *const LooseGround, depth: f32, tiles: *const LooseGroundTiles, frustum: Frustum, eye: Vec3, near: Near) std.mem.Allocator.Error!void {
    const coarse = tiles.slotOf(near.sheet, null);
    var slots: u32 = LooseGroundTiles.none;
    if (coarse != LooseGroundTiles.none) {
        slots = @intCast(patches.slots.items.len);
        patches.slots_by_sheet.items[near.sheet] = slots;
        try patches.slots.append(patches.gpa, coarse);
        for (0..ground.fine_parts * ground.fine_parts) |part| try patches.slots.append(patches.gpa, tiles.slotOf(near.sheet, part));
    }
    const outline = &ground.outlines[near.sheet];
    const skin = if (near.sheet < patches.skin_of.len) patches.skin_of[near.sheet] else LooseGroundSkin.none;
    // A piece may be that of several sheets.
    const has_skin = skin != LooseGroundSkin.none;
    if (has_skin) {
        if (!patches.is_skinned.items[skin]) {
            const is_pressed = patches.is_pressed.items[skin];
            const piece = &patches.skin_pieces[skin];
            try patches.skinned.append(patches.gpa, .{ .piece = skin, .level = piece.levelFrom(eye, is_pressed), .is_pressed = is_pressed, .is_finer = is_pressed and piece.awayFrom(eye) < LooseGroundSkin.finer_reach });
        }
        patches.is_skinned.items[skin] = true;
        // The rest is its underside.
        if (eye.y >= outline.high) return;
    }
    const is_touched = slots != LooseGroundTiles.none;
    var errors = patches.piles.errorsOf(near.sheet, depth);
    for (&errors, outline.errors) |*err, of_floor| err.* += of_floor;
    const plain = reachesOf(&errors, reach_untouched);
    const touched = if (is_touched) reachesOf(&errors, reach_touched) else plain;
    const reaches = if (is_touched) &touched else &plain;
    var size: u5 = size_max;
    while (size > whole and near.distance < reaches[size - 1]) size -= 1;
    const selection: Selection = .{
        .patches = patches,
        .ground = ground,
        .touched_parts = if (is_touched) tiles.touchedParts(near.sheet) else 0,
        .frustum = frustum,
        .eye = eye,
        .distance = near.distance,
        .sheet = near.sheet,
        .slots = slots,
        .corner = ground.cornerOf(&ground.sheets[near.sheet]),
        .outline = outline,
        .high = outline.high + rise_most * depth,
        .plain = &plain,
        .touched = &touched,
        .has_skin = has_skin,
    };
    if (size > whole) return selection.append(.{ 0, 0 }, size, reaches);
    return selection.visit(.{ 0, 0 }, whole);
}

/// How far patches of each size go where the floor is even, m. Made once, as powers are slow for thousands of sheets a frame.
const reaches_even: [size_max + 1]f32 = made: {
    var reaches: [size_max + 1]f32 = undefined;
    for (&reaches, 0..) |*reach, size| reach.* = reach_min * std.math.pow(f32, reach_growth, size);
    break :made reaches;
};

/// How far from the camera patches of each size go, `errors` being as `LooseGroundOutline.errors`.
fn reachesOf(errors: *const @FieldType(LooseGroundOutline, "errors"), scale: f32) [size_max + 1]f32 {
    var reaches: [size_max + 1]f32 = undefined;
    var least: f32 = 0;
    for (&reaches, 0..) |*reach, size| {
        // With every sample, a patch is one size below the first that leaves some out.
        const err = if (size + 1 >= whole and size + 1 - whole < errors.len) errors[size + 1 - whole] else 0;
        reach.* = @max(scale * reaches_even[size], err * reach_per_error, least * 1.3);
        least = reach.*;
    }
    return reaches;
}

const Selection = struct {
    patches: *LooseGroundPatches,
    ground: *const LooseGround,
    /// As `LooseGroundTiles.touchedParts` has them.
    touched_parts: u64,
    frustum: Frustum,
    eye: Vec3,
    /// How far the sheet is from that, m.
    distance: f32,
    sheet: u32,
    slots: u32,
    /// Of the sheet, world x and z.
    corner: [2]f32,
    outline: *const LooseGroundOutline,
    high: f32,
    plain: *const [size_max + 1]f32,
    touched: *const [size_max + 1]f32,
    has_skin: bool,

    fn sideOf(s: *const Selection, size: u5) f32 {
        return s.ground.sheetSize() / @as(f32, @floatFromInt(@as(u32, 1) << (whole - size)));
    }

    /// Adds the square of `size` at `at`, m from the sheet's corner, or what it is made of.
    fn visit(s: *const Selection, at: [2]f32, size: u5) std.mem.Allocator.Error!void {
        const side = s.sideOf(size);
        if (!s.isCovered(at, side)) return;
        const box: core.math.Aabb = .{
            .min = .{ .x = s.corner[0] + at[0], .y = s.outline.low - strip_most, .z = s.corner[1] + at[1] },
            .max = .{ .x = s.corner[0] + at[0] + side, .y = s.high, .z = s.corner[1] + at[1] + side },
        };
        if (size < whole and !s.frustum.intersects(box)) return;
        const touched = s.touched_parts != 0 and s.touched_parts & s.partsUnder(at, side) != 0;
        const reaches = if (touched) s.touched else s.plain;
        if (size == 0 or distanceTo(box, s.eye) >= reaches[size - 1]) return s.append(at, size, reaches);
        const half = side / 2;
        for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |quarter| {
            try s.visit(.{ at[0] + half * quarter[0], at[1] + half * quarter[1] }, size - 1);
        }
    }

    fn partsUnder(s: *const Selection, at: [2]f32, side: f32) u64 {
        const parts = s.ground.fine_parts;
        return LooseGroundTiles.partsIn(at, .{ at[0] + side, at[1] + side }, s.ground.sheetSize() / @as(f32, @floatFromInt(parts)), parts);
    }

    fn append(s: *const Selection, at: [2]f32, size: u5, reaches: *const [size_max + 1]f32) std.mem.Allocator.Error!void {
        const step: u5 = size -| whole;
        const side = s.sideOf(@min(size, whole));
        // The largest have none to move onto.
        const reach = if (size == size_max) 1e6 else reaches[size];
        // Not on its way yet where it takes over from smaller ones, whose corners are right on its own by then.
        const before = if (size == 0) 0 else reaches[size - 1] + side * std.math.sqrt2;
        const from = @min(@max(reach * (1 - morph_share), before), std.math.lerp(if (size == 0) 0 else reaches[size - 1], reach, morph_latest));
        if (!s.has_skin) try s.addRims(at, side, step);
        const patch: Patch = .{
            .sheet = s.sheet,
            .slots = s.slots,
            .corner = at,
            .spacing = side / quads,
            .step = @as(u32, 1) << step,
            .morph_from = from,
            .morph_to = reach,
        };
        if (!s.has_skin) try s.patches.by_step[step].append(s.patches.gpa, patch);
        if (s.eye.y < s.outline.high and s.distance < under_reach) try s.patches.under[step].append(s.patches.gpa, patch);
    }

    /// Adds those of the patch at `at` that comes next.
    fn addRims(s: *const Selection, at: [2]f32, side: f32, step: u5) std.mem.Allocator.Error!void {
        if (!s.anyIn(s.outline.rims[0] | s.outline.rims[1], at, side)) return;
        const across = @as(usize, quads) >> step;
        const square = side / @as(f32, @floatFromInt(across));
        const patch: u25 = @intCast(s.patches.by_step[step].items.len);
        for (0..across) |z| for (0..across) |x| {
            const low = [2]f32{ at[0] + square * @as(f32, @floatFromInt(x)), at[1] + square * @as(f32, @floatFromInt(z)) };
            // Its corners move back by up to one square as it gets farther.
            const from = [2]f32{ @max(low[0] - square, 0), @max(low[1] - square, 0) };
            for (s.outline.rims, [_]bool{ false, true }) |rims, by_other| {
                if (s.anyIn(rims, from, 2 * square)) try s.patches.rims[step].append(s.patches.gpa, .{ .x = @intCast(x), .z = @intCast(z), .by_other = by_other, .patch = patch });
            }
        };
    }

    fn isCovered(s: *const Selection, at: [2]f32, side: f32) bool {
        return s.anyIn(s.outline.covered, at, side);
    }

    /// Whether any of `blocks`, a bit for each square of 2 by 2 samples, is in the square of `side` at `at`.
    fn anyIn(s: *const Selection, blocks: u64, at: [2]f32, side: f32) bool {
        const block = s.ground.spacing * 2;
        const x: usize = @intFromFloat(@floor(at[0] / block + 0.01));
        const z: usize = @intFromFloat(@floor(at[1] / block + 0.01));
        const end_x: usize = @intFromFloat(@ceil((at[0] + side) / block - 0.01));
        const end_z: usize = @intFromFloat(@ceil((at[1] + side) / block - 0.01));
        for (z..@min(end_z, LooseGroundOutline.blocks)) |row| for (x..@min(end_x, LooseGroundOutline.blocks)) |column| {
            if (blocks >> @intCast(row * LooseGroundOutline.blocks + column) & 1 == 1) return true;
        };
        return false;
    }
};

/// 0 inside `box`.
fn distanceTo(box: core.math.Aabb, point: Vec3) f32 {
    const x = @max(box.min.x - point.x, 0, point.x - box.max.x);
    const y = @max(box.min.y - point.y, 0, point.y - box.max.y);
    const z = @max(box.min.z - point.z, 0, point.z - box.max.z);
    return @sqrt(x * x + y * y + z * z);
}

const testing = std.testing;

/// Sees everything.
const open: Frustum = .{ .planes = @splat(.{ .normal = .{ .x = 0, .y = 1, .z = 0 }, .d = 1e6 }) };

/// A level floor of `across` by `across` sheets with `press` in it. Free with `deinit`.
const Scene = struct {
    ground: LooseGround,
    tiles: LooseGroundTiles,
    patches: LooseGroundPatches,

    fn init(across: usize, press: LooseGround.Press, eye: Vec3) !Scene {
        const gpa = testing.allocator;
        const sheets = try gpa.alloc(LooseGround.Sheet, across * across);
        for (sheets, 0..) |*sheet, i| {
            sheet.* = .{ .at = .{ @intCast(i % across), @intCast(i / across) }, .base = 0 };
        }
        const samples = try gpa.alloc(LooseGround.Sample, sheets.len * LooseGround.samples_per_sheet);
        @memset(samples, .{ .height = 0, .inside = 5, .inside_other = 5, .light = .{ 0, 0 } });
        var ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = sheets, .samples = samples, .outlines = &.{} };
        const outlines = try gpa.alloc(LooseGroundOutline, sheets.len);
        for (outlines, 0..) |*outline, i| outline.* = .of(&ground, i);
        ground.outlines = outlines;
        var scene: Scene = .{ .ground = ground, .tiles = try .init(gpa, ground), .patches = .{ .gpa = gpa } };
        try scene.tiles.plan(&.{press}, &.{0}, .{ .eye = eye, .steps = 0, .seconds = 1 });
        try scene.patches.select(&ground, 0.2, &scene.tiles, open, eye);
        return scene;
    }

    fn deinit(scene: *Scene) void {
        scene.tiles.deinit();
        scene.patches.deinit();
        testing.allocator.free(scene.ground.sheets);
        testing.allocator.free(scene.ground.samples);
        testing.allocator.free(scene.ground.outlines);
    }

    /// The one patch over a place, whose sheets are 1.28 m long.
    fn over(scene: *const Scene, x: f32, z: f32) !Patch {
        var found: ?Patch = null;
        for (scene.patches.by_step) |list| for (list.items) |patch| {
            const from = scene.ground.cornerOf(&scene.ground.sheets[patch.sheet]);
            const side = patch.spacing * quads;
            const low = [2]f32{ from[0] + patch.corner[0], from[1] + patch.corner[1] };
            if (x < low[0] or x >= low[0] + side or z < low[1] or z >= low[1] + side) continue;
            try testing.expectEqual(null, found);
            found = patch;
        };
        return found.?;
    }
};

test "patches cover the ground once, coarser far away, and finer where something was pressed in" {
    const press: LooseGround.Press = .{ .at = .{ .x = 5, .y = 0, .z = 3 }, .half_width = 0.1, .half_length = 0.1, .share = 1 };
    var scene: Scene = try .init(24, press, .{ .x = 3, .y = 1.7, .z = 3 });
    defer scene.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    for (0..500) |_| _ = try scene.over(30 * prng.random().float(f32), 30 * prng.random().float(f32));
    try testing.expect((try scene.over(5, 3)).spacing < (try scene.over(1, 3)).spacing);
    try testing.expectEqual(quads, (try scene.over(29, 29)).step);
}

test "sheets come from the nearest to the farthest, but for those about as far" {
    var patches: LooseGroundPatches = .{ .gpa = testing.allocator };
    defer patches.deinit();
    var prng: std.Random.DefaultPrng = .init(3);
    for (0..2000) |i| try patches.seen.append(testing.allocator, .{ .sheet = @intCast(i), .distance = 200 * prng.random().float(f32) });
    try patches.order();
    var found: std.StaticBitSet(2000) = .empty;
    var farthest: f32 = 0;
    for (patches.near.items) |near| {
        found.set(near.sheet);
        try testing.expect(near.distance > @min(farthest, Near.bin_size * (Near.bins - 1)) - Near.bin_size);
        farthest = @max(farthest, near.distance);
    }
    try testing.expectEqual(2000, found.count());
}

test "a size only starts where the corners of the one below have moved onto its own" {
    const press: LooseGround.Press = .{ .at = .{ .x = 100, .y = 0, .z = 3 }, .half_width = 0.1, .half_length = 0.1, .share = 1 };
    const eye: Vec3 = .{ .x = 3, .y = 1.7, .z = 3 };
    var scene: Scene = try .init(24, press, eye);
    defer scene.deinit();
    const reaches = reachesOf(&scene.ground.outlines[0].errors, reach_untouched);
    var sizes: std.EnumSet(enum { small, large }) = .empty;
    for (scene.patches.by_step) |list| for (list.items) |patch| {
        const smallest = scene.ground.sheetSize() / (1 << whole) / quads;
        const size: usize = std.math.log2_int(u32, @intFromFloat(@round(patch.spacing * @as(f32, @floatFromInt(patch.step)) / smallest)));
        if (size < size_max) try testing.expectEqual(reaches[size], patch.morph_to);
        if (size == 0) continue;
        try testing.expect(patch.morph_from >= reaches[size - 1] and patch.morph_from < patch.morph_to);
        sizes.insert(if (size > whole) .large else .small);
        const from = scene.ground.cornerOf(&scene.ground.sheets[patch.sheet]);
        const side = patch.spacing * quads;
        const low: Vec3 = .{ .x = from[0] + patch.corner[0], .y = 0, .z = from[1] + patch.corner[1] };
        try testing.expect(distanceTo(.{ .min = low, .max = low.add(.{ .x = side, .y = 0.4, .z = side }) }, eye) >= reaches[size - 1] - 1e-3);
    };
    try testing.expectEqual(2, sizes.count());
}

test "ground is only looked at from below by an eye under its floor" {
    const press: LooseGround.Press = .{ .at = .{ .x = 100, .y = 0, .z = 3 }, .half_width = 0.1, .half_length = 0.1, .share = 1 };
    for ([_]f32{ 1.7, -1.7 }) |height| {
        var scene: Scene = try .init(3, press, .{ .x = 0.6, .y = height, .z = 0.6 });
        defer scene.deinit();
        for (scene.patches.by_step, scene.patches.under) |all, under| try testing.expectEqual(if (height < 0) all.items.len else 0, under.items.len);
    }
}

test "only squares near where the ground ends at a ledge get a side" {
    const press: LooseGround.Press = .{ .at = .{ .x = 100, .y = 0, .z = 3 }, .half_width = 0.1, .half_length = 0.1, .share = 1 };
    var scene: Scene = try .init(3, press, .{ .x = 0.6, .y = 1.7, .z = 0.6 });
    defer scene.deinit();
    for (scene.patches.rims) |list| try testing.expectEqual(0, list.items.len);
    // The first sheet ends in the middle of its samples 5 and 6 along x.
    const gpa = testing.allocator;
    const samples = try gpa.dupe(LooseGround.Sample, scene.ground.samples);
    defer gpa.free(samples);
    for (samples[0..LooseGround.samples_per_sheet], 0..) |*sample, i| {
        const away: f16 = @floatCast(0.08 * (5.5 - @as(f32, @floatFromInt(i % LooseGround.sheet_side))));
        sample.inside = away;
        sample.inside_other = away;
        sample.ledges[1] = .{ .away = away, .drop = 1 };
    }
    var ground = scene.ground;
    ground.samples = samples;
    const outlines = try gpa.dupe(LooseGroundOutline, ground.outlines);
    defer gpa.free(outlines);
    ground.outlines = outlines;
    outlines[0] = .of(&ground, 0);
    try scene.patches.select(&ground, 0.2, &scene.tiles, open, .{ .x = 0.6, .y = 1.7, .z = 0.6 });
    var count: usize = 0;
    for (scene.patches.rims, scene.patches.by_step) |rims, list| for (rims.items) |rim| {
        const patch = list.items[rim.patch];
        const square = patch.spacing * @as(f32, @floatFromInt(patch.step));
        const from = patch.corner[0] + square * @as(f32, @floatFromInt(rim.x));
        // It ends 36 cm on.
        try testing.expect(patch.sheet == 0 and from <= 0.36 + 0.16 + square and from + square >= 0.36 - 0.16);
        count += 1;
    };
    try testing.expect(count >= 16);
}

test "what was pressed in only gets finer as one walks up to it, though its fine tiles come one by one" {
    const press: LooseGround.Press = .{ .at = .{ .x = 9.6, .y = 0, .z = 3.2 }, .half_width = 0.5, .half_length = 0.5, .share = 1 };
    var scene: Scene = try .init(10, press, .{ .x = 0.5, .y = 1.7, .z = 3.2 });
    defer scene.deinit();
    const spots = [_][2]f32{ .{ 9.3, 2.9 }, .{ 9.3, 3.5 }, .{ 9.9, 2.9 }, .{ 9.9, 3.5 }, .{ 9.6, 3.2 } };
    var before: [spots.len]f32 = @splat(std.math.inf(f32));
    var x: f32 = 0.5;
    while (x < 8) : (x += 0.05) {
        const eye: Vec3 = .{ .x = x, .y = 1.7, .z = 3.2 };
        try scene.tiles.plan(&.{press}, &.{}, .{ .eye = eye, .steps = 0, .seconds = 1 });
        try scene.patches.select(&scene.ground, 0.2, &scene.tiles, open, eye);
        for (spots, &before) |spot, *apart| {
            const patch = try scene.over(spot[0], spot[1]);
            const now = patch.spacing * @as(f32, @floatFromInt(patch.step));
            try testing.expect(now <= apart.* * 1.001);
            apart.* = now;
        }
    }
    try testing.expect(before[4] < 0.03);
}
