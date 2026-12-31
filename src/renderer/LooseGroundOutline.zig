//! How high the floor of a sheet of a `LooseGround` reaches: worked out from its samples once, as going over those of a
//! whole map takes a while. And how high what lies on a floor is drawn.

const std = @import("std");
const LooseGround = @import("LooseGround.zig");

/// Plain data. Make one for each sheet, on any thread, with `of`.
pub const LooseGroundOutline = @This();

/// The lowest and highest of its floor, world m.
low: f32,
high: f32,
/// Whether it has no floor at all.
is_bare: bool = false,

/// Works out that of the sheet `index` of `ground`, whose `outlines` it does not read.
pub fn of(ground: *const LooseGround, index: usize) LooseGroundOutline {
    const sheet = &ground.sheets[index];
    const samples = ground.samplesOf(index);
    var outline: LooseGroundOutline = .{ .low = sheet.base, .high = sheet.base, .is_bare = true };
    for (0..LooseGround.sheet_quads + 1) |z| for (0..LooseGround.sheet_quads + 1) |x| {
        const sample = &samples[LooseGround.sampleIndex(@intCast(x), @intCast(z))];
        if (sample.insideOf() <= 0) continue;
        const height = sheet.base + sample.height;
        outline.low = if (outline.is_bare) height else @min(outline.low, height);
        outline.high = if (outline.is_bare) height else @max(outline.high, height);
        outline.is_bare = false;
    };
    for (0..LooseGround.sheet_quads) |z| for (0..LooseGround.sheet_quads) |x| {
        if (hasCorner(samples, x, z)) outline.is_bare = false;
    };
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

/// As far apart as a floor's end and a ledge are at most, m, that are the same.
const ledge_same = 0.02;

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
    return @min(shareBy(&ledges[0], full), shareBy(&ledges[1], full));
}

fn shareBy(ledge: *const LooseGround.Ledge, full: f32) f32 {
    const from = @as(f32, ledge.away) + ledge_over;
    const away = @abs(from);
    const least = @max(std.math.clamp(1 - @as(f32, ledge.drop) / full, 0, 1), std.math.clamp(rim_least / full, rim_share, 0.5));
    const reach = @min(ledge_least + ledge_slope * @min(full, @as(f32, ledge.drop)), ledge_most);
    const past = 1 - @min(away / reach, 1);
    const side: f32 = if (from < 0) -1 else 1;
    return least + (1 - least) * (1 - std.math.pow(f32, past, bend(least))) * side;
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
const ledge_over = 0.002;
const rim_least = 0.02;
const rim_share = 0.3;
const loose_thin = 0.012;
const loose_lift = 0.002;
const loose_rise = 0.012;

const testing = std.testing;

test "a sheet reaches from its lowest floor to its highest, and is bare without any" {
    var samples: [LooseGround.samples_per_sheet]LooseGround.Sample = undefined;
    const sheets = [_]LooseGround.Sheet{.{ .at = .{ 0, 0 }, .base = 2 }};
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    // Only up to half of it is floor, and rises 0.1 m a sample.
    for (&samples, 0..) |*sample, i| {
        const x = @as(f32, @floatFromInt(i % LooseGround.sheet_side)) - 1;
        const inside: f16 = if (x <= 8) 1 else -1;
        sample.* = .{ .height = @floatCast(0.1 * x), .inside = inside, .inside_other = inside, .light = .{ 0, 0 } };
    }
    const half = LooseGroundOutline.of(&ground, 0);
    try testing.expect(!half.is_bare);
    try testing.expectEqual(2, half.low);
    try testing.expectApproxEqAbs(2.8, half.high, 1e-3);
    for (&samples) |*sample| {
        sample.inside = -1;
        sample.inside_other = -1;
    }
    try testing.expect(LooseGroundOutline.of(&ground, 0).is_bare);
}

test "a sharp corner of a floor that ends between the samples is found" {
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
        var found = false;
        for (0..LooseGround.sheet_quads) |z| for (0..LooseGround.sheet_quads) |x| {
            if (hasCorner(&samples, x, z)) found = true;
        };
        try testing.expect(found);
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
