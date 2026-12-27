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

/// Those squares along each side of a sheet.
pub const blocks = LooseGround.sheet_quads / 2;

/// How far off a mesh is where the floor ends within a square, of its side.
const end_error = 0.1;
/// This near a ledge ground about 0.2 m deep bends, m, and how far off a mesh is
/// there: by this times its squares' side to the power of 1.5, m. Less than squared, as
/// `onMesh` in `shaders/loose_ground.slang` has it meet the ledge in any case.
const ledge_reach = 0.5;
const ledge_bend = 0.11;

/// Works out that of the sheet `index` of `ground`, whose `outlines` it does not read.
pub fn of(ground: *const LooseGround, index: usize) LooseGroundOutline {
    const sheet = &ground.sheets[index];
    const samples = ground.samplesOf(index);
    var outline: LooseGroundOutline = .{ .low = sheet.base, .high = sheet.base, .errors = @splat(0), .covered = 0 };
    var any = false;
    for (0..LooseGround.sheet_quads + 1) |z| for (0..LooseGround.sheet_quads + 1) |x| {
        const sample = &samples[LooseGround.sampleIndex(@intCast(x), @intCast(z))];
        if (sample.inside <= 0) continue;
        const height = sheet.base + sample.height;
        outline.low = if (any) @min(outline.low, height) else height;
        outline.high = if (any) @max(outline.high, height) else height;
        any = true;
        for ([_]usize{ (x -| 1) / 2, @min(x / 2, blocks - 1) }) |bx| for ([_]usize{ (z -| 1) / 2, @min(z / 2, blocks - 1) }) |bz| {
            outline.covered |= @as(u64, 1) << @intCast(bz * blocks + bx);
        };
    };
    for (&outline.errors, 1..) |*err, power| err.* = errorOf(ground, samples, @as(usize, 1) << @intCast(power));
    // A coarser one is never better, whatever it happens to hit.
    for (1..outline.errors.len) |i| outline.errors[i] = @max(outline.errors[i], outline.errors[i - 1]);
    return outline;
}

/// How far off a mesh of every `step`th sample is, m.
fn errorOf(ground: *const LooseGround, samples: *const [LooseGround.samples_per_sheet]LooseGround.Sample, step: usize) f32 {
    const length = @as(f32, @floatFromInt(step)) * ground.spacing;
    var most: f32 = 0;
    for (0..LooseGround.sheet_quads + 1) |z| for (0..LooseGround.sheet_quads + 1) |x| {
        const sample = &samples[LooseGround.sampleIndex(@intCast(x), @intCast(z))];
        const from_x = @min(x / step * step, LooseGround.sheet_quads - step);
        const from_z = @min(z / step * step, LooseGround.sheet_quads - step);
        var corners: [4]*const LooseGround.Sample = undefined;
        for (&corners, 0..) |*corner, i| corner.* = &samples[LooseGround.sampleIndex(@intCast(from_x + (i & 1) * step), @intCast(from_z + (i >> 1) * step))];
        const u = @as(f32, @floatFromInt(x - from_x)) / @as(f32, @floatFromInt(step));
        const v = @as(f32, @floatFromInt(z - from_z)) / @as(f32, @floatFromInt(step));
        const height = std.math.lerp(std.math.lerp(@as(f32, corners[0].height), corners[1].height, u), std.math.lerp(@as(f32, corners[2].height), corners[3].height, u), v);
        if (sample.inside > 0) most = @max(most, @abs(height - sample.height));
        for (corners) |corner| if ((corner.inside > 0) != (sample.inside > 0)) {
            most = @max(most, end_error * length);
        };
        if (sample.inside > 0 and sample.ledge < ledge_reach) most = @max(most, ledge_bend * length * @sqrt(length));
    };
    return most;
}

const testing = std.testing;

test "where the floor bends or ends, the mesh stays fine farther away, and has none where there is no floor" {
    var samples: [LooseGround.samples_per_sheet]LooseGround.Sample = @splat(.{ .height = 0, .inside = 5, .ledge = 5, .drop = 0, .light = .{ 0, 0 } });
    const sheets = [_]LooseGround.Sheet{.{ .at = .{ 0, 0 }, .base = 0 }};
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    const flat = LooseGroundOutline.of(&ground, 0);
    try testing.expectEqual(0, flat.errors[3]);
    try testing.expectEqual(std.math.maxInt(u64), flat.covered);
    // Only the first quarter along x is floor.
    for (&samples, 0..) |*sample, i| {
        const x = i % LooseGround.sheet_side;
        if (x > 5) sample.inside = -1;
    }
    const ended = LooseGroundOutline.of(&ground, 0);
    try testing.expect(ended.errors[0] > 0);
    try testing.expectEqual(0, ended.covered >> (blocks - 1) & 1);
    try testing.expectEqual(1, ended.covered & 1);
    for (&samples, 0..) |*sample, i| sample.* = .{ .height = if (i % LooseGround.sheet_side == 6) 0.05 else 0, .inside = 5, .ledge = 5, .drop = 0, .light = .{ 0, 0 } };
    try testing.expect(LooseGroundOutline.of(&ground, 0).errors[0] > 0.02);
}
