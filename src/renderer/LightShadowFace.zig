//! One way a dynamic light looks when its shadows are drawn: a square
//! pyramid from the light. A lamp has six, one along each axis of the world,
//! and a narrow spot light one, around its cone. Only maths;
//! `vulkan/LightShadowPass.zig` draws them.

const std = @import("std");
const core = @import("core");
const DrawList = @import("DrawList.zig");

const Aabb = core.math.Aabb;
const Vec3 = core.math.Vec3;

/// Plain data; build with `of`.
pub const LightShadowFace = @This();

/// The most a light has.
pub const count_max = 6;
/// Pixels past each edge of a face, for filters to read.
const guard_pixels = 6;
/// The widest cone one face holds, as its half-angle, radians.
const cone_max = std.math.degreesToRadians(60);
/// What is nearer to a light than this share of its range casts no shadow,
/// as the lamp around it, between these, m. Nearer makes depths
/// coarser, and farther lets a torch held against a wall shine through it.
/// Must match `tracedShadow` in `shaders/reflection_rays.slang`.
const near_share = 0.02;
const near_min = 0.05;
const near_max = 0.12;

position: Vec3,
/// Unit length, square to each other.
u: Vec3,
v: Vec3,
forward: Vec3,
/// Half the face's width, 1 m from the light.
slope: f32,
/// The nearest things it holds, and the farthest that matter, m.
near: f32,
range: f32,

/// How many faces hold all that `light` shines on.
pub fn countOf(light: DrawList.Light) u32 {
    return if (isNarrow(light)) 1 else count_max;
}

fn isNarrow(light: DrawList.Light) bool {
    const spot = light.spot orelse return false;
    return spot.cone_outer <= cone_max;
}

/// Face `index` of `light`, in maps of `size` pixels a side. The six of a
/// lamp are along -X, +X, -Y, +Y, -Z, and +Z; must match `lightVisibility`
/// in `shaders/light_shadows.slang`.
pub fn of(light: DrawList.Light, index: u32, size: u32) LightShadowFace {
    const pixels: f32 = @floatFromInt(size);
    const wider = pixels / (pixels - 2 * guard_pixels);
    var face: LightShadowFace = .{
        .position = light.position,
        .u = undefined,
        .v = undefined,
        .forward = undefined,
        .slope = wider,
        .near = std.math.clamp(light.range * near_share, near_min, near_max),
        .range = light.range,
    };
    if (isNarrow(light)) {
        const spot = light.spot.?;
        face.slope = @max(@tan(spot.cone_outer), 0.01) * wider;
        face.forward = spot.direction.normalized();
        const beside: Vec3 = if (@abs(face.forward.y) < 0.9) .{ .x = 0, .y = 1, .z = 0 } else .{ .x = 1, .y = 0, .z = 0 };
        face.u = beside.cross(face.forward).normalized();
        face.v = face.forward.cross(face.u);
        return face;
    }
    const axes = [3]Vec3{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 } };
    const axis = index / 2;
    face.forward = axes[axis].scale(if (index % 2 == 0) -1 else 1);
    face.u = axes[(axis + 1) % 3];
    face.v = axes[(axis + 2) % 3];
    return face;
}

/// The dot products of (world point, 1) with these, the first three over the
/// last, are its place in the map, 0 to 1, and its depth: 1 at `near`, 0
/// infinitely far.
pub fn rows(face: LightShadowFace) [4][4]f32 {
    const half = 0.5 / face.slope;
    return .{
        face.row(face.u.scale(half).add(face.forward.scale(0.5))),
        face.row(face.v.scale(half).add(face.forward.scale(0.5))),
        .{ 0, 0, 0, face.near },
        face.row(face.forward),
    };
}

fn row(face: LightShadowFace, axis: Vec3) [4]f32 {
    return .{ axis.x, axis.y, axis.z, -axis.dot(face.position) };
}

/// Whether anything in `box` can shade what the light reaches through the
/// face. Conservative.
pub fn sees(face: LightShadowFace, box: Aabb) bool {
    if (!reaches(face.position, face.range, box)) return false;
    const low = box.min.sub(face.position);
    const high = box.max.sub(face.position);
    const inward = [_]Vec3{
        face.forward,
        face.forward.scale(face.slope).add(face.u),
        face.forward.scale(face.slope).sub(face.u),
        face.forward.scale(face.slope).add(face.v),
        face.forward.scale(face.slope).sub(face.v),
    };
    for (inward) |n| {
        const farthest: Vec3 = .{ .x = if (n.x >= 0) high.x else low.x, .y = if (n.y >= 0) high.y else low.y, .z = if (n.z >= 0) high.z else low.z };
        if (n.dot(farthest) < 0) return false;
    }
    return true;
}

/// Whether any of `box` is within `range` of `position`.
pub fn reaches(position: Vec3, range: f32, box: Aabb) bool {
    const nearest: Vec3 = .{
        .x = std.math.clamp(position.x, box.min.x, box.max.x),
        .y = std.math.clamp(position.y, box.min.y, box.max.y),
        .z = std.math.clamp(position.z, box.min.z, box.max.z),
    };
    const away = nearest.sub(position);
    return away.dot(away) < range * range;
}

const testing = std.testing;

fn placeIn(face: LightShadowFace, p: Vec3) [3]f32 {
    var out: [4]f32 = undefined;
    for (&out, face.rows()) |*value, r| value.* = p.x * r[0] + p.y * r[1] + p.z * r[2] + r[3];
    return .{ out[0] / out[3], out[1] / out[3], out[2] / out[3] };
}

test "each way from a lamp lands inside the face along its longest axis" {
    const lamp: DrawList.Light = .{ .position = .{ .x = 3, .y = -2, .z = 5 }, .intensity = 1, .range = 10 };
    try testing.expectEqual(6, countOf(lamp));
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    for (0..500) |_| {
        const away = [3]f32{ random.float(f32) - 0.5, random.float(f32) - 0.5, random.float(f32) - 0.5 };
        var axis: u32 = 0;
        for (1..3) |i| if (@abs(away[i]) > @abs(away[axis])) {
            axis = @intCast(i);
        };
        const face: LightShadowFace = .of(lamp, 2 * axis + @intFromBool(away[axis] > 0), 512);
        const p = lamp.position.add(.{ .x = away[0] * 8, .y = away[1] * 8, .z = away[2] * 8 });
        const place = placeIn(face, p);
        // As the shader finds it.
        const longest = @abs(away[axis]);
        try testing.expectApproxEqAbs(0.5 + 0.5 / face.slope * away[(axis + 1) % 3] / longest, place[0], 1e-4);
        try testing.expectApproxEqAbs(0.5 + 0.5 / face.slope * away[(axis + 2) % 3] / longest, place[1], 1e-4);
        try testing.expect(@min(place[0], place[1]) > 0 and @max(place[0], place[1]) < 1);
        try testing.expect(face.sees(.fromCenterHalf(p, .{ .x = 0.01, .y = 0.01, .z = 0.01 })));
    }
}

test "a narrow spot light has one face around its cone, and a wide one six" {
    var light: DrawList.Light = .{
        .position = .{ .x = 0, .y = 4, .z = 0 },
        .intensity = 1,
        .range = 10,
        .spot = .{ .direction = .{ .x = 0, .y = -1, .z = 0 }, .cone_inner = 0.2, .cone_outer = 0.5 },
    };
    try testing.expectEqual(1, countOf(light));
    const face: LightShadowFace = .of(light, 0, 512);
    const small: Vec3 = .{ .x = 0.1, .y = 0.1, .z = 0.1 };
    try testing.expect(face.sees(.fromCenterHalf(.zero, small)));
    try testing.expect(face.sees(.fromCenterHalf(.{ .x = 4 * @tan(0.5), .y = 0, .z = 0 }, small)));
    try testing.expect(!face.sees(.fromCenterHalf(.{ .x = 5, .y = 0, .z = 0 }, small)));
    try testing.expect(!face.sees(.fromCenterHalf(.{ .x = 0, .y = 6, .z = 0 }, small)));
    try testing.expect(!face.sees(.fromCenterHalf(.{ .x = 0, .y = -7, .z = 0 }, small)));
    light.spot.?.cone_outer = 1.3;
    try testing.expectEqual(6, countOf(light));
}

test "depths fall from the light outward" {
    const face: LightShadowFace = .of(.{ .position = .zero, .intensity = 1, .range = 10 }, 5, 512);
    try testing.expectApproxEqAbs(1, placeIn(face, .{ .x = 0, .y = 0, .z = face.near })[2], 1e-5);
    try testing.expect(placeIn(face, .{ .x = 0, .y = 0, .z = 1 })[2] > placeIn(face, .{ .x = 0, .y = 0, .z = 2 })[2]);
}
