//! Finds where the light of what lies on a sheet of a `LooseGround` is to be read for the corners of its closed mesh: not
//! right at a ledge, as that is of what is below, nor by either one at a corner, nor past the other side of a narrow wall.
//! Done as the mesh is made: for every corner in every frame it took a tenth of the time of drawing it all.

const std = @import("std");
const LooseGround = @import("LooseGround.zig");

/// Plain data.
pub const LooseGroundSkinLight = @This();

ground: *const LooseGround,
sheet: u32,

/// So far in from an edge, m, samples hold no light of what is below it.
pub const reach = 0.12;
/// The least that going there gets away from all edges, of how far it goes, where no other one is near: less than to a
/// corner's middle.
const gains = 0.35;
/// One for each edge near it, and one more, as what is known of how far off those are is rounded at corners.
const steps = 3;

/// How far from `at`, world x and z, that is, m along x and z.
pub fn offset(light: LooseGroundSkinLight, at: [2]f32) [2]f32 {
    const apart = 0.02;
    var there = at;
    var away = light.awayAt(there);
    for (0..steps) |_| {
        const lacks = reach - away;
        if (lacks < 0.002) break;
        var inward = [2]f32{
            light.awayAt(.{ there[0] + apart, there[1] }) - light.awayAt(.{ there[0] - apart, there[1] }),
            light.awayAt(.{ there[0], there[1] + apart }) - light.awayAt(.{ there[0], there[1] - apart }),
        };
        const length = @max(std.math.hypot(inward[0], inward[1]), 0.2 * apart);
        for (&inward) |*value| value.* /= length;
        const next = light.awayAt(.{ there[0] + lacks * inward[0], there[1] + lacks * inward[1] });
        // Else it came nearer to another edge than it got away from this one: the farthest from both is between.
        const gone = if (next >= away + gains * lacks) lacks else std.math.clamp(0.5 * (lacks + next - away), 0, lacks);
        for (&there, inward) |*value, way| value.* += gone * way;
        away = light.awayAt(there);
    }
    if (away < light.ground.spacing) there = light.onFloor(there);
    return .{ there[0] - at[0], there[1] - at[1] };
}

/// The place nearest to `at` whose light is only that of samples on the floor: on a narrow wall any other has some of
/// what is below it.
fn onFloor(light: LooseGroundSkinLight, at: [2]f32) [2]f32 {
    const place, const share = light.placeOf(at);
    var found: [2]f32 = @splat(0);
    var whole: f32 = 0;
    for ([_][2]i32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |to| {
        if (awayOf(light.sampleAt(.{ place[0] + to[0], place[1] + to[1] })) <= 0) continue;
        // Never nothing, as it may lie right on one past the edge.
        const weight = 1e-3 + (if (to[0] == 1) share[0] else 1 - share[0]) * (if (to[1] == 1) share[1] else 1 - share[1]);
        for (&found, place, to) |*sum, from, step| sum.* += weight * @as(f32, @floatFromInt(from + step));
        whole += weight;
    }
    if (whole == 0) return at;
    const corner = light.ground.cornerOf(&light.ground.sheets[light.sheet]);
    for (&found, corner) |*value, from| value.* = from + value.* / whole * light.ground.spacing;
    return found;
}

/// How far the next ledge of either kind is, m, by the samples round `at`; below 0 past it.
fn awayAt(light: LooseGroundSkinLight, at: [2]f32) f32 {
    const place, const share = light.placeOf(at);
    var away: [2]f32 = @splat(0);
    for ([_][2]i32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |to| {
        const weight = (if (to[0] == 1) share[0] else 1 - share[0]) * (if (to[1] == 1) share[1] else 1 - share[1]);
        for (&away, &light.sampleAt(.{ place[0] + to[0], place[1] + to[1] }).ledges) |*sum, *ledge| sum.* += weight * ledge.away;
    }
    return @min(away[0], away[1]);
}

fn awayOf(sample: *const LooseGround.Sample) f32 {
    return @min(sample.ledges[0].away, sample.ledges[1].away);
}

/// The sample before `at` along x and z, and how far on it is from there to the next. A sheet has one more all round.
fn placeOf(light: LooseGroundSkinLight, at: [2]f32) struct { [2]i32, [2]f32 } {
    const corner = light.ground.cornerOf(&light.ground.sheets[light.sheet]);
    var place: [2]i32 = undefined;
    var share: [2]f32 = undefined;
    for (&place, &share, at, corner) |*low, *on, value, from| {
        const own = std.math.clamp((value - from) / light.ground.spacing, -1, LooseGround.sheet_quads + 1);
        low.* = @min(@as(i32, @intFromFloat(@floor(own))), LooseGround.sheet_quads);
        on.* = own - @as(f32, @floatFromInt(low.*));
    }
    return .{ place, share };
}

fn sampleAt(light: LooseGroundSkinLight, place: [2]i32) *const LooseGround.Sample {
    return &light.ground.samplesOf(light.sheet)[LooseGround.sampleIndex(place[0], place[1])];
}

const testing = std.testing;

/// A sheet whose floor is only between `low` and `high`, m from its corner.
const Floor = struct {
    sheets: [1]LooseGround.Sheet = .{.{ .at = .{ 0, 0 }, .base = 0 }},
    samples: [LooseGround.samples_per_sheet]LooseGround.Sample = undefined,

    fn lay(floor: *Floor, low: [2]f32, high: [2]f32) LooseGround {
        const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &floor.sheets, .samples = &floor.samples, .outlines = &.{} };
        for (&floor.samples, 0..) |*sample, i| {
            const at = [2]f32{ (@as(f32, @floatFromInt(i % LooseGround.sheet_side)) - 1) * ground.spacing, (@as(f32, @floatFromInt(i / LooseGround.sheet_side)) - 1) * ground.spacing };
            const away = @min(at[0] - low[0], high[0] - at[0], at[1] - low[1], high[1] - at[1]);
            sample.* = .{ .height = 0, .inside = @floatCast(away), .inside_other = @floatCast(away), .light = .{ 0, 0 }, .ledges = .{ .{ .away = 5, .drop = 0 }, .{ .away = @floatCast(away), .drop = 1 } } };
        }
        return ground;
    }
};

test "light is read well in from an edge, and from both at a corner" {
    var floor: Floor = .{};
    const ground = floor.lay(.{ 0.3, 0.3 }, .{ 1.1, 1.1 });
    const light: LooseGroundSkinLight = .{ .ground = &ground, .sheet = 0 };
    try testing.expectEqual([2]f32{ 0, 0 }, light.offset(.{ 0.7, 0.7 }));
    const from_edge = light.offset(.{ 0.3, 0.7 });
    try testing.expectApproxEqAbs(reach, from_edge[0], 0.01);
    try testing.expectApproxEqAbs(0, from_edge[1], 0.01);
    const from_corner = light.offset(.{ 0.3, 0.3 });
    for (from_corner) |value| try testing.expect(value > 0.08);
}

test "light on a narrow wall is only read from samples on it" {
    for ([_]f32{ 0.1, 0.13, 0.16, 0.22 }) |wide| for (0..8) |i| {
        var floor: Floor = .{};
        const low = 0.5 + 0.01 * @as(f32, @floatFromInt(i));
        const ground = floor.lay(.{ low, -1 }, .{ low + wide, 3 });
        const light: LooseGroundSkinLight = .{ .ground = &ground, .sheet = 0 };
        for ([_]f32{ 0, 0.3, 0.5, 0.8, 1 }) |share| {
            const at = [2]f32{ low + share * wide, 0.61 };
            const by = light.offset(at);
            const place, const on = light.placeOf(.{ at[0] + by[0], at[1] + by[1] });
            for ([_]i32{ 0, 1 }, [_]f32{ 1 - on[0], on[0] }) |to, weight| {
                if (weight > 0.01) try testing.expect(awayOf(light.sampleAt(.{ place[0] + to, place[1] })) > 0);
            }
            // As far along it as before.
            try testing.expectApproxEqAbs(0, by[1], 0.01);
        }
    };
}
