//! What the mesh of a `LooseGround` needs to know of a sheet: worked out from
//! its samples once, as going over those of a whole map takes a while.

const std = @import("std");
const LooseGround = @import("LooseGround.zig");

/// Plain data. Make one for each sheet, on any thread, with `of`.
pub const LooseGroundOutline = @This();

/// The lowest and highest of its floor, world m.
low: f32,
high: f32,
/// How far off a mesh is that has every second, fourth, eighth, or sixteenth sample, m.
errors: [std.math.log2(LooseGround.sheet_quads)]f32,
/// A bit for each square of 2 by 2 samples that has any ground, row by row.
covered: u64,
/// The same for those that it ends in at a ledge, by `Sample.inside`, and by `Sample.inside_other` where that differs.
rims: [2]u64 = @splat(0),

/// Those squares along each side of a sheet.
pub const blocks = LooseGround.sheet_quads / 2;

/// How deep the ground is taken to lie, m, for how much a mesh has to bend at ledges.
const depth_usual = 0.3;

/// Works out that of the sheet `index` of `ground`, whose `outlines` it does not read.
pub fn of(ground: *const LooseGround, index: usize) LooseGroundOutline {
    const sheet = &ground.sheets[index];
    const samples = ground.samplesOf(index);
    var outline: LooseGroundOutline = .{ .low = sheet.base, .high = sheet.base, .errors = @splat(0), .covered = 0, .rims = .{ rimsOf(samples, false), rimsOf(samples, true) } };
    var any = false;
    for (0..LooseGround.sheet_quads + 1) |z| for (0..LooseGround.sheet_quads + 1) |x| {
        const sample = &samples[LooseGround.sampleIndex(@intCast(x), @intCast(z))];
        if (sample.insideOf() <= 0) continue;
        const height = sheet.base + sample.height;
        outline.low = if (any) @min(outline.low, height) else height;
        outline.high = if (any) @max(outline.high, height) else height;
        any = true;
        for ([_]usize{ (x -| 1) / 2, @min(x / 2, blocks - 1) }) |bx| for ([_]usize{ (z -| 1) / 2, @min(z / 2, blocks - 1) }) |bz| {
            outline.covered |= @as(u64, 1) << @intCast(bz * blocks + bx);
        };
    };
    for (0..LooseGround.sheet_quads) |z| for (0..LooseGround.sheet_quads) |x| {
        if (hasCorner(samples, x, z)) outline.covered |= @as(u64, 1) << @intCast(z / 2 * blocks + x / 2);
    };
    for (&outline.errors, 1..) |*err, power| err.* = errorOf(ground, samples, @as(usize, 1) << @intCast(power));
    // A coarser one is never better, whatever it happens to hit.
    for (1..outline.errors.len) |i| outline.errors[i] = @max(outline.errors[i], outline.errors[i - 1]);
    return outline;
}

/// Whether some of the ground is in the square of samples from `x` and `z` on, where two of its ends meet, even if none
/// of its samples is on it.
fn hasCorner(samples: *const [LooseGround.samples_per_sheet]LooseGround.Sample, x: usize, z: usize) bool {
    var corners: [4]*const LooseGround.Sample = undefined;
    for (&corners, 0..) |*corner, i| corner.* = &samples[LooseGround.sampleIndex(@intCast(x + (i & 1)), @intCast(z + (i >> 1)))];
    // The sides of its two triangles: one of these gets farthest inside of both ends where it is as far in as by either.
    for ([_][2]u2{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 2 }, .{ 1, 3 }, .{ 2, 3 } }) |side| {
        const from = corners[side[0]];
        const to = corners[side[1]];
        const before = @as(f32, from.inside) - from.inside_other;
        const after = @as(f32, to.inside) - to.inside_other;
        if ((before > 0) == (after > 0)) continue;
        const share = before / (before - after);
        if (from.inside + (@as(f32, to.inside) - from.inside) * share > -ledge_over) return true;
    }
    return false;
}

fn rimsOf(samples: *const [LooseGround.samples_per_sheet]LooseGround.Sample, by_other: bool) u64 {
    var rims: u64 = 0;
    for (0..blocks) |bz| for (0..blocks) |bx| {
        var is_in = false;
        var is_out = false;
        var is_ledge = false;
        var differs = !by_other;
        for (2 * bz..2 * bz + 3) |z| for (2 * bx..2 * bx + 3) |x| {
            const sample = &samples[LooseGround.sampleIndex(@intCast(x), @intCast(z))];
            const inside: f32 = if (by_other) sample.inside_other else sample.inside;
            // Between the two it is either, by how the shader takes the ledge there.
            is_in = is_in or inside >= -ledge_over;
            is_out = is_out or inside < 0;
            differs = differs or sample.inside != sample.inside_other;
            is_ledge = is_ledge or sample.lip.out[0] != 0 or sample.lip.out[1] != 0 or
                @abs(@min(sample.ledges[0].away, sample.ledges[1].away) - sample.insideOf()) < ledge_same;
        };
        if (is_in and is_out and is_ledge and differs) rims |= @as(u64, 1) << @intCast(bz * blocks + bx);
    };
    return rims;
}

/// As far apart as a floor's end and a ledge are at most, m, that are the same.
const ledge_same = 0.02;

/// How far off a mesh of every `step`th sample is, m: in height, and in where it ends.
fn errorOf(ground: *const LooseGround, samples: *const [LooseGround.samples_per_sheet]LooseGround.Sample, step: usize) f32 {
    const length = @as(f32, @floatFromInt(step)) * ground.spacing;
    var most: f32 = 0;
    for (0..LooseGround.sheet_quads + 1) |z| for (0..LooseGround.sheet_quads + 1) |x| {
        const sample = &samples[LooseGround.sampleIndex(@intCast(x), @intCast(z))];
        const from_x = @min(x / step * step, LooseGround.sheet_quads - step);
        const from_z = @min(z / step * step, LooseGround.sheet_quads - step);
        const u = @as(f32, @floatFromInt(x - from_x)) / @as(f32, @floatFromInt(step));
        const v = @as(f32, @floatFromInt(z - from_z)) / @as(f32, @floatFromInt(step));
        // As the two triangles of a square are, see `patchIndices` in vulkan/LooseGroundPass.zig.
        const shares = if (u + v < 1) [4]f32{ 1 - u - v, u, v, 0 } else [4]f32{ 0, 1 - v, 1 - u, u + v - 1 };
        var height: f32 = 0;
        var insides: [2]f32 = @splat(0);
        for (shares, 0..) |share, i| {
            if (share == 0) continue;
            const corner = &samples[LooseGround.sampleIndex(@intCast(from_x + (i & 1) * step), @intCast(from_z + (i >> 1) * step))];
            height += share * surfaceOf(corner, length);
            insides[0] += share * corner.inside;
            insides[1] += share * corner.inside_other;
        }
        const inside = @min(insides[0], insides[1]);
        if ((inside > 0) != (sample.insideOf() > 0)) {
            most = @max(most, @min(@abs(sample.insideOf()), length));
        } else if (inside > 0) {
            most = @max(most, @abs(height - surfaceOf(sample, 0)));
        }
    };
    return most;
}

/// How high the ground's surface is over the sheet's base, m, drawn with corners `length` apart, or as it is for 0.
/// As `shareBy` and `LooseSpot.onMesh` in `shaders/loose_ground.slang` have it.
fn surfaceOf(sample: *const LooseGround.Sample, length: f32) f32 {
    return sample.height + depth_usual * @min(shareBy(&sample.ledges[0], depth_usual, length), shareBy(&sample.ledges[1], depth_usual, length));
}

/// How far over the floor ground `full` m deep is drawn `inside` m from the end of that and as far from `ledges` as
/// they say, m; null where none is. As `untouchedAt` and `raisedBy` in `shaders/loose_ground.slang` have it.
pub fn drawnAt(inside: f32, ledges: [2]LooseGround.Ledge, full: f32) ?f32 {
    const is_ledge = @abs(@min(ledges[0].away, ledges[1].away) - inside) < ledge_same;
    if (inside <= @as(f32, if (is_ledge) -ledge_over else 0) or full <= 0) return null;
    const share = shareOf(&ledges, full);
    if (share <= 0) return null;
    const more = full * share - loose_thin * share;
    if (more <= 0) return null;
    return loose_lift * share + more * more / (more + loose_rise * share);
}

fn shareOf(ledges: *const [2]LooseGround.Ledge, full: f32) f32 {
    return @min(shareBy(&ledges[0], full, 0), shareBy(&ledges[1], full, 0));
}

fn shareBy(ledge: *const LooseGround.Ledge, full: f32, length: f32) f32 {
    const from = @as(f32, ledge.away) + ledge_over;
    const away = @abs(from);
    const least = @max(std.math.clamp(1 - @as(f32, ledge.drop) / full, 0, 1), std.math.clamp(rim_least / full, rim_share, 0.5));
    const reach = @min(ledge_least + ledge_slope * @min(full, @as(f32, ledge.drop)), ledge_most);
    const past = 1 - @min(away / reach, 1);
    const side: f32 = if (from < 0) -1 else 1;
    const share = least + (1 - least) * (1 - std.math.pow(f32, past, bend(least))) * side;
    if (length == 0) return share;
    const most = (1 - least) * away / @min(ledge_squares * length, ledge_known);
    return least + std.math.clamp(share - least, -most, most);
}

/// How round the ground gets toward a ledge right at which `least` of it is left: straight where that is much,
/// so that over the steps of a stair it is a slope.
pub fn bend(least: f32) f32 {
    return @max(2 - 1.5 * least, 1.05);
}

/// These must match those in `shaders/loose_ground.slang`.
const ledge_slope = 2.5;
const ledge_least = 0.02;
const ledge_most = 0.7;
const ledge_squares = 1.2;
const ledge_known = 0.72;
const ledge_over = 0.002;
const rim_least = 0.02;
const rim_share = 0.3;
const loose_thin = 0.012;
const loose_lift = 0.002;
const loose_rise = 0.012;

const testing = std.testing;

test "where the floor bends or ends, the mesh stays fine farther away, and has none where there is no floor" {
    var samples: [LooseGround.samples_per_sheet]LooseGround.Sample = @splat(.{ .height = 0, .inside = 5, .inside_other = 5, .light = .{ 0, 0 } });
    const sheets = [_]LooseGround.Sheet{.{ .at = .{ 0, 0 }, .base = 0 }};
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    const flat = LooseGroundOutline.of(&ground, 0);
    try testing.expect(flat.errors[3] < 1e-5);
    try testing.expectEqual(std.math.maxInt(u64), flat.covered);
    // Only the first quarter along x is floor.
    for (&samples, 0..) |*sample, i| {
        const x = i % LooseGround.sheet_side;
        if (x > 5) {
            sample.inside = -1;
            sample.inside_other = -1;
        }
    }
    const ended = LooseGroundOutline.of(&ground, 0);
    try testing.expect(ended.errors[0] > 0);
    try testing.expectEqual(0, ended.covered >> (blocks - 1) & 1);
    try testing.expectEqual(1, ended.covered & 1);
    for (&samples, 0..) |*sample, i| sample.* = .{ .height = if (i % LooseGround.sheet_side == 6) 0.05 else 0, .inside = 5, .inside_other = 5, .light = .{ 0, 0 } };
    try testing.expect(LooseGroundOutline.of(&ground, 0).errors[0] > 0.02);
}

test "a sharp corner of a floor that ends between the samples is covered, and what is past it is not" {
    var samples: [LooseGround.samples_per_sheet]LooseGround.Sample = undefined;
    const sheets = [_]LooseGround.Sheet{.{ .at = .{ 0, 0 }, .base = 0 }};
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    const half = @sqrt(0.5);
    // Its tip is so far from a sample, in samples, and it widens from there toward +X.
    for ([_][2]f32{ .{ 11.774, 1.634 }, .{ 9.05, 5.5 }, .{ 7.9, 7.5 }, .{ 5.5, 8.98 } }) |tip| {
        for (&samples, 0..) |*sample, i| {
            const x = (@as(f32, @floatFromInt(i % LooseGround.sheet_side)) - 1 - tip[0]) * ground.spacing;
            const z = (@as(f32, @floatFromInt(i / LooseGround.sheet_side)) - 1 - tip[1]) * ground.spacing;
            sample.* = .{ .height = 0, .inside = @floatCast(half * (x - z)), .inside_other = @floatCast(half * (x + z)), .light = .{ 0, 0 } };
        }
        const covered = LooseGroundOutline.of(&ground, 0).covered;
        const block = [2]usize{ @trunc(tip[0] / 2), @trunc(tip[1] / 2) };
        try testing.expectEqual(1, covered >> @intCast(block[1] * blocks + block[0]) & 1);
        try testing.expectEqual(0, covered >> @intCast(block[1] * blocks + block[0] - 1) & 1);
    }
}

test "ground gets thin toward a deep ledge, and is all there far from any and over a step it covers" {
    const at = struct {
        fn at(away: f16, drop: f16) f32 {
            return @max(shareOf(&.{ .{}, .{ .away = away, .drop = drop } }, 0.5), 0);
        }
    }.at;
    try testing.expectApproxEqAbs(1, at(LooseGround.Ledge.far_off, 0), 1e-4);
    // Right there a side is left.
    try testing.expectApproxEqAbs(rim_share, at(-ledge_over, 2), 1e-4);
    try testing.expect(at(0.1, 2) > rim_share and at(0.1, 2) < at(0.3, 2) and at(0.3, 2) < 1);
    try testing.expectApproxEqAbs(1, at(0.7, 2), 1e-4);
    // A step 20 cm down is under it.
    try testing.expectApproxEqAbs(0.6, at(-ledge_over, 0.2), 1e-3);
}

test "the mesh is finer at a corner of a ledge than along a straight one" {
    const straight = ledgesError(false);
    const corner = ledgesError(true);
    try testing.expect(corner > 0.02);
    try testing.expect(straight < corner / 2);
}

/// Of every fourth sample, of a floor that ends in a ledge along x, and along z too if `both`.
fn ledgesError(both: bool) f32 {
    var samples: [LooseGround.samples_per_sheet]LooseGround.Sample = undefined;
    for (&samples, 0..) |*sample, i| {
        const x: f32 = @floatFromInt(i % LooseGround.sheet_side);
        const z: f32 = @floatFromInt(i / LooseGround.sheet_side);
        const away = 0.08 * if (both) @min(10.5 - x, 10.5 - z) else 10.5 - x;
        sample.* = .{ .height = 0, .inside = @floatCast(away), .inside_other = @floatCast(away), .ledges = .{ .{}, .{ .away = @floatCast(away), .drop = 2 } }, .light = .{ 0, 0 } };
    }
    const sheets = [_]LooseGround.Sheet{.{ .at = .{ 0, 0 }, .base = 0 }};
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    return errorOf(&ground, &samples, 4);
}
