//! Checks `shaders/subsurface.slang`, compiled to C++, against what Cycles'
//! random walk (Blender 5.4, on the CPU) made of OpenPBR subsurface of a mean
//! free path of 1 with no specular.

const std = @import("std");
const testing = std.testing;

/// Must match `Case` in subsurface_check.slang.
const Case = extern struct {
    color: [3]f32 = @splat(0),
    mean_free_path: [3]f32 = @splat(1),
    anisotropy: f32 = 0,
    at: f32 = 0,
    bins: u32 = 0,
    result: [3]f32 = @splat(0),
};

/// In the order of `entries` in runner.cpp.
const Check = enum(u32) { spread, through, returned, outside, shares, wrapped, ratios, same_surface };

extern fn subsurface_check_run(check: Check, cases: [*]Case, count: u32) void;

fn run(check: Check, case: Case) [3]f32 {
    var cases = [_]Case{case};
    subsurface_check_run(check, &cases, cases.len);
    return cases[0].result;
}

test "light spreads as far as in Cycles, which a hard shadow's edge on a thick block showed" {
    const colors = [_]f32{ 0.2, 0.35, 0.5, 0.65, 0.8, 0.95 };
    const spreads = [_]f32{ 0.314, 0.424, 0.559, 0.737, 0.983, 1.247 };
    for (colors, spreads) |color, spread| {
        try testing.expectApproxEqRel(spread, run(.spread, .{ .color = @splat(color) })[0], 0.03);
        try testing.expectApproxEqRel(2.5 * spread, run(.spread, .{ .color = @splat(color), .anisotropy = 0.6 })[0], 0.03);
    }
    // Far more than any material needs, but finite.
    try testing.expect(run(.spread, .{ .color = @splat(1), .anisotropy = 1 })[0] < 200);
    try testing.expectEqual(0, run(.spread, .{ .color = @splat(1), .mean_free_path = @splat(0) })[0]);
}

test "as much light crosses a slab as in Cycles" {
    const thicknesses = [_]f32{ 0.25, 1, 2, 4, 8 };
    const dark = [_]f32{ 0.83, 0.46, 0.20, 0.04, 0.00 };
    const middle = [_]f32{ 0.87, 0.58, 0.35, 0.13, 0.02 };
    const bright = [_]f32{ 0.88, 0.64, 0.45, 0.27, 0.12 };
    for (thicknesses, dark, middle, bright) |thickness, a, b, c| {
        const through = run(.through, .{ .color = .{ 0.2, 0.5, 0.8 }, .at = thickness });
        // The measurements have two decimals.
        for ([_]f32{ a, b, c }, through) |expected, share| try testing.expectApproxEqAbs(expected, share, 0.015);
    }
}

test "a thin slab sends back as much less than a thick one as in Cycles" {
    const thicknesses = [_]f32{ 0.25, 0.5, 1, 2, 4, 8 };
    const dark = [_]f32{ 0.37, 0.60, 0.83, 0.97, 0.99, 1.00 };
    const middle = [_]f32{ 0.23, 0.41, 0.64, 0.87, 0.98, 1.00 };
    const bright = [_]f32{ 0.15, 0.27, 0.45, 0.67, 0.86, 0.97 };
    for (thicknesses, dark, middle, bright) |thickness, a, b, c| {
        const color: [3]f32 = .{ 0.2, 0.5, 0.8 };
        const returned = run(.returned, .{ .color = color, .at = thickness });
        for ([_]f32{ a, b, c }, returned, color) |expected, share, whole| try testing.expectApproxEqAbs(expected * whole, share * whole, 0.02);
    }
    try testing.expectEqual([3]f32{ 0, 0, 0 }, run(.returned, .{ .color = @splat(0.5) }));
}

test "all light crosses no thickness, and less each longer way" {
    var before: [3]f32 = @splat(1);
    for (0..40) |i| {
        const through = run(.through, .{ .color = .{ 0, 0.5, 1 }, .at = @as(f32, @floatFromInt(i)) * 0.25 });
        for (&before, through) |*last, share| {
            if (i == 0) try testing.expectApproxEqAbs(1, share, 1e-6) else try testing.expect(share < last.*);
            last.* = share;
        }
    }
    try testing.expectEqual([3]f32{ 0, 0, 0 }, run(.through, .{ .color = @splat(0.5), .mean_free_path = @splat(0), .at = 0.01 }));
}

test "all light lands beside the line or on it, less farther away" {
    try testing.expectApproxEqAbs(1, run(.outside, .{})[0], 1e-4);
    var before: f32 = 1.001;
    for (0..100) |i| {
        const share = run(.outside, .{ .at = @as(f32, @floatFromInt(i)) * 0.1 })[0];
        try testing.expect(share < before);
        before = share;
    }
    try testing.expect(before < 0.02);
}

test "the blur's bins hold all light but what lands beyond them, for every colour" {
    for ([_]u32{ 5, 12, 24 }) |bins| {
        const ratios: [3]f32 = .{ 1, 0.25, 1.0 / 255.0 };
        const sums = run(.shares, .{ .color = ratios, .bins = bins, .at = @floatFromInt(bins - 1) });
        try testing.expectApproxEqAbs(0.985, sums[0], 0.005);
        for (sums[1..]) |sum| try testing.expectApproxEqAbs(1, sum, 1e-4);

        for (1..bins) |i| {
            const start = 9 * std.math.pow(f32, @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(bins)), 2);
            for (ratios, run(.shares, .{ .color = ratios, .bins = bins, .at = @floatFromInt(i - 1) })) |ratio, sum| {
                try testing.expectApproxEqAbs(1 - run(.outside, .{ .at = start / ratio })[0], sum, 1e-4);
            }
        }
    }
}

test "the blur's odd and even bins hold together what all of them do" {
    const ratios: [3]f32 = .{ 1, 0.5, 0.1 };
    for (0..6) |pairs| {
        const all = run(.shares, .{ .color = ratios, .bins = 12, .at = @floatFromInt(2 * pairs) });
        const nearest = run(.shares, .{ .color = ratios, .bins = 12 });
        const odd = run(.shares, .{ .color = ratios, .bins = 12, .anisotropy = 1, .at = @floatFromInt(pairs) });
        const even = run(.shares, .{ .color = ratios, .bins = 12, .anisotropy = 2, .at = @floatFromInt(pairs) });
        for (all, nearest, odd, even) |whole, own, a, b| try testing.expectApproxEqAbs(whole, a + b - own, 1e-5);
    }
}

test "light around a bend adds none over all directions, and none is plain diffuse" {
    const widths = [3]f32{ 0, 0.3, 1 };
    const steps = 2000;
    var sums: [3]f64 = @splat(0);
    for (0..steps) |i| {
        const cosine = (@as(f32, @floatFromInt(i)) + 0.5) / steps * 2 - 1;
        const wrapped = run(.wrapped, .{ .color = widths, .at = cosine });
        try testing.expectApproxEqAbs(@max(cosine, 0), wrapped[0], 1e-6);
        for (&sums, wrapped) |*sum, value| sum.* += value * 2.0 / steps;
    }
    for (sums) |sum| try testing.expectApproxEqAbs(0.5, sum, 1e-3);
}

test "each colour's share of the widest spread survives packing, never as none" {
    const ratios = run(.ratios, .{ .color = .{ 0.02, 0.01, 0.0025 } });
    for ([_]f32{ 1, 0.5, 0.125 }, ratios) |expected, ratio| try testing.expectApproxEqAbs(expected, ratio, 0.5 / 255.0 + 1e-6);
    try testing.expectEqual([3]f32{ 1.0 / 255.0, 1, 1.0 / 255.0 }, run(.ratios, .{ .color = .{ 0, 1, 0 } }));
    try testing.expectEqual([3]f32{ 1, 1, 1 }, run(.ratios, .{}));
}

test "light on the same flat surface counts in full, and hardly any from far behind it" {
    const beside = run(.same_surface, .{ .color = .{ 0.01, 0.005, 0 }, .mean_free_path = .{ 0.02, 0, 0 } });
    try testing.expectEqual([3]f32{ 1, 1, 1 }, beside);
    const behind = run(.same_surface, .{ .color = .{ 0.01, 0.005, 0 }, .mean_free_path = .{ 0.02, 0, 0 }, .at = 0.2 });
    try testing.expect(behind[0] < 0.01 and behind[1] < behind[0] and behind[2] == 0);
}
