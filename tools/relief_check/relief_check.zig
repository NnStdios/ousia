//! Checks how `shaders/relief.slang` reads horizons, compiled from Slang to
//! C++: that each direction finds its own, whichever way the UVs go.

const std = @import("std");
const testing = std.testing;

/// Must match `Case` in `relief_check.slang`.
const Case = extern struct {
    even: [4]f32,
    odd: [4]f32,
    tangent: [4]f32 = .{ 1, 0, 0, 1 },
    direction: [3]f32,
    visibility: f32 = undefined,
};

extern fn relief_check_run(cases: [*]Case, count: u32) void;

/// How much light from `turn_degrees` from +X toward +Y, `sine` high, gets
/// past `horizons`, sines at 0, 45, 90 deg and on around, on a surface facing
/// +Z with `tangent`.
fn visibility(horizons: [8]f32, tangent: [4]f32, turn_degrees: f32, sine: f32) f32 {
    const turn = std.math.degreesToRadians(turn_degrees);
    const along = @sqrt(1 - sine * sine);
    var case: Case = .{
        .even = .{ horizons[0], horizons[2], horizons[4], horizons[6] },
        .odd = .{ horizons[1], horizons[3], horizons[5], horizons[7] },
        .tangent = tangent,
        .direction = .{ along * @cos(turn), along * @sin(turn), sine },
    };
    relief_check_run(@ptrCast(&case), 1);
    return case.visibility;
}

const straight: [4]f32 = .{ 1, 0, 0, 1 };

test "each direction reads its own horizon" {
    for (0..8) |high| {
        var horizons: [8]f32 = @splat(0);
        horizons[high] = 0.5;
        for (0..8) |from| {
            const seen = visibility(horizons, straight, @as(f32, @floatFromInt(from)) * 45, 0.3);
            try testing.expectApproxEqAbs(@as(f32, if (from == high) 0 else 1), seen, 1e-3);
            const around = visibility(horizons, straight, @as(f32, @floatFromInt(from)) * 45 - 360, 0.3);
            try testing.expectApproxEqAbs(seen, around, 1e-3);
        }
    }
}

test "mirrored and turned UVs turn the horizons with them" {
    // Something high up the image, at 90 deg.
    const horizons: [8]f32 = .{ 0, 0, 0.5, 0, 0, 0, 0, 0 };
    const cases = [_]struct { tangent: [4]f32, shaded_from: f32 }{
        .{ .tangent = straight, .shaded_from = 90 },
        // Its bitangent the other way.
        .{ .tangent = .{ 1, 0, 0, -1 }, .shaded_from = 270 },
        // +U along +Y, up the image along -X.
        .{ .tangent = .{ 0, 1, 0, 1 }, .shaded_from = 180 },
        // Mirrored across.
        .{ .tangent = .{ -1, 0, 0, -1 }, .shaded_from = 90 },
    };
    for (cases) |case| {
        for ([_]f32{ 0, 90, 180, 270 }) |from| {
            const expected: f32 = if (from == case.shaded_from) 0 else 1;
            try testing.expectApproxEqAbs(expected, visibility(horizons, case.tangent, from, 0.3), 1e-3);
        }
    }
}

test "between directions the horizon is between theirs, without a jump" {
    const horizons: [8]f32 = .{ 0.7, 0.2, 0.7, 0.2, 0.7, 0.2, 0.7, 0.2 };
    var last = visibility(horizons, straight, 0, 0.45);
    try testing.expectApproxEqAbs(0, last, 1e-3);
    try testing.expectApproxEqAbs(1, visibility(horizons, straight, 45, 0.45), 1e-3);
    for (1..361) |degree| {
        const now = visibility(horizons, straight, @floatFromInt(degree), 0.45);
        try testing.expect(@abs(now - last) < 0.25);
        last = now;
    }
}

test "without anything in its way light is whole down to the surface, and gone under it" {
    const flat: [8]f32 = @splat(0);
    try testing.expectEqual(1, visibility(flat, straight, 20, 0));
    try testing.expectEqual(1, visibility(flat, straight, 20, 1));
    try testing.expectEqual(0, visibility(flat, straight, 20, -0.2));
}

test "light grows from a little under the horizon up to it" {
    const horizons: [8]f32 = @splat(0.5);
    try testing.expectApproxEqAbs(0, visibility(horizons, straight, 10, 0.39), 1e-3);
    try testing.expectApproxEqAbs(0.5, visibility(horizons, straight, 10, 0.45), 1e-2);
    try testing.expectApproxEqAbs(1, visibility(horizons, straight, 10, 0.51), 1e-3);
}
