//! How a material places its images: an affine map of a mesh's UVs, whose V
//! runs down the image as glTF's and ours do.

const std = @import("std");
const core = @import("core");
const Vec2 = core.math.Vec2;

/// `u' = m[0] . (u, v, 1)`, `v' = m[1] . (u, v, 1)`.
pub const UvTransform = @This();

m: [2][3]f32 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 } },

pub const identity: UvTransform = .{};

/// Two transforms closer than this place images alike.
const tolerance = 1e-5;

pub fn apply(transform: UvTransform, uv: Vec2) Vec2 {
    const m = transform.m;
    return .{
        .x = m[0][0] * uv.x + m[0][1] * uv.y + m[0][2],
        .y = m[1][0] * uv.x + m[1][1] * uv.y + m[1][2],
    };
}

/// Scales, turns by `radians` (clockwise where V runs up, which is
/// counter-clockwise where it runs down), then moves by `offset`.
pub fn placed(scale: [2]f32, radians: f32, offset: [2]f32) UvTransform {
    const c = @cos(radians);
    const s = @sin(radians);
    return .{ .m = .{
        .{ c * scale[0], s * scale[1], offset[0] },
        .{ -s * scale[0], c * scale[1], offset[1] },
    } };
}

/// `first`, then `second`.
pub fn then(first: UvTransform, second: UvTransform) UvTransform {
    var result: UvTransform = undefined;
    for (&result.m, second.m) |*row, by| {
        for (row, 0..) |*cell, column| cell.* = by[0] * first.m[0][column] + by[1] * first.m[1][column];
        row[2] += by[2];
    }
    return result;
}

/// The same placement where V runs the other way.
pub fn flipped(transform: UvTransform) UvTransform {
    const flip: UvTransform = .{ .m = .{ .{ 1, 0, 0 }, .{ 0, -1, 1 } } };
    return flip.then(transform).then(flip);
}

pub fn equals(a: UvTransform, b: UvTransform) bool {
    for (a.m, b.m) |row_a, row_b| {
        for (row_a, row_b) |x, y| if (!(@abs(x - y) <= tolerance)) return false;
    }
    return true;
}

const testing = std.testing;

fn expectUv(want: [2]f32, got: Vec2) !void {
    try testing.expectApproxEqAbs(want[0], got.x, 1e-5);
    try testing.expectApproxEqAbs(want[1], got.y, 1e-5);
}

test "placing scales, then turns, then moves" {
    const quarter = std.math.pi / 2.0;
    const transform = placed(.{ 2, 3 }, quarter, .{ 10, 20 });
    try expectUv(.{ 10, 18 }, transform.apply(.{ .x = 1, .y = 0 }));
    try expectUv(.{ 13, 20 }, transform.apply(.{ .x = 0, .y = 1 }));
    const steps = placed(.{ 2, 3 }, 0, .{ 0, 0 }).then(placed(.{ 1, 1 }, quarter, .{ 0, 0 })).then(placed(.{ 1, 1 }, 0, .{ 10, 20 }));
    try testing.expect(steps.equals(transform));
}

test "a flipped transform acts on flipped UVs" {
    const transform = placed(.{ 2, 3 }, 0.5, .{ 0.1, 0.2 });
    const uv: Vec2 = .{ .x = 0.3, .y = 0.4 };
    const up = transform.apply(uv);
    const down = transform.flipped().apply(.{ .x = uv.x, .y = 1 - uv.y });
    try expectUv(.{ up.x, 1 - up.y }, down);
}

test "Blender's own KHR_texture_transform of a Mapping node is that node, flipped" {
    // As `texture_transform_blender_to_gltf` writes location (0.1, 0.2), rotation 0.5, scale (2, 3);
    // Blender turns counter-clockwise where V runs up.
    const mapping = placed(.{ 2, 3 }, -0.5, .{ 0.1, 0.2 });
    const offset: [2]f32 = .{ 0.1 - 3 * @sin(@as(f32, 0.5)), 1 - 0.2 - 3 * @cos(@as(f32, 0.5)) };
    try testing.expect(mapping.flipped().equals(placed(.{ 2, 3 }, 0.5, offset)));
}

test "different placements are not equal" {
    try testing.expect(!identity.equals(placed(.{ 1, 1 }, 0, .{ 0.5, 0 })));
    try testing.expect(!identity.equals(placed(.{ std.math.nan(f32), 1 }, 0, .{ 0, 0 })));
}
