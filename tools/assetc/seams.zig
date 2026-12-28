//! Closes the seams of a lightmap. Each piece of floor or wall has light of
//! its own, worked out apart from that of the one beside it, so that a shadow
//! that goes over both may jump where they meet: here both sides give way until
//! they agree.

const std = @import("std");
const core = @import("core");
const lightmap_bake = @import("lightmap_bake.zig");
const Vec2 = core.math.Vec2;
const Vec3 = core.math.Vec3;
const Map = core.map_format.Map;
const Image = lightmap_bake.Image;

/// How far apart both sides are compared along an edge, m.
const step = 0.08;
/// Pieces that turn by more than this, as the cosine, are lit differently for a reason.
const turn_most = 0.6;
/// How far a spot may be from another piece to be on it, m.
const near = 0.02;
/// Closer than this in the image, in texels, two spots are the same.
const same_place = 0.05;
/// The squares triangles are looked up by, m.
const cell = 1.0;
/// How often all of them are gone over, and how much of what is off goes away each time.
const rounds = 48;
const relax = 0.6;

const Cell = [3]i32;
const Grid = std.AutoHashMapUnmanaged(Cell, std.ArrayList(u32));

/// A spot of the map as one of the pieces that meet there has it.
const Spot = struct {
    /// Its texels, and how much of each is seen there up close, where light is read smoothly.
    texels: [taps]u32,
    weights: [taps]f32,

    const across = 4;
    const taps = across * across;

    fn init(image: *const Image, uv: Vec2) Spot {
        var first: [2]i32 = undefined;
        var shares: [2][across]f32 = undefined;
        for (&first, &shares, [_]f32{ uv.x, uv.y }, [_]u32{ image.width, image.height }) |*low, *weights, at, size| {
            const texel = at * @as(f32, @floatFromInt(size)) - 0.5;
            low.* = @as(i32, @intFromFloat(@floor(texel))) - 1;
            weights.* = spline(texel - @floor(texel));
        }
        var spot: Spot = undefined;
        for (&spot.texels, &spot.weights, 0..) |*texel, *weight, i| {
            const x = std.math.clamp(first[0] + @as(i32, @intCast(i % across)), 0, @as(i32, @intCast(image.width)) - 1);
            const y = std.math.clamp(first[1] + @as(i32, @intCast(i / across)), 0, @as(i32, @intCast(image.height)) - 1);
            texel.* = @as(u32, @intCast(y)) * image.width + @as(u32, @intCast(x));
            weight.* = shares[0][i % across] * shares[1][i / across];
        }
        return spot;
    }

    /// The cubic B-spline that shaders read light with.
    fn spline(f: f32) [across]f32 {
        const f2 = f * f;
        const f3 = f2 * f;
        return .{ (1 - 3 * f + 3 * f2 - f3) / 6, (4 - 6 * f2 + 3 * f3) / 6, (1 + 3 * f + 3 * f2 - 3 * f3) / 6, f3 / 6 };
    }

    fn light(spot: *const Spot, image: *const Image) [3]f32 {
        var sum: [3]f32 = @splat(0);
        for (spot.texels, spot.weights) |texel, weight| for (&sum, image.texels[texel][0..3]) |*to, value| {
            to.* += weight * value;
        };
        return sum;
    }

    fn add(spot: *const Spot, image: *Image, amount: [3]f32) void {
        for (spot.texels, spot.weights) |texel, weight| for (image.texels[texel][0..3], amount) |*value, more| {
            value.* = @max(value.* + weight * more, 0);
        };
    }

    fn weigh(spot: *const Spot) f32 {
        var sum: f32 = 0;
        for (spot.weights) |weight| sum += weight * weight;
        return sum;
    }
};

const Seam = struct { sides: [2]Spot };

const Corner = struct {
    at: Vec3,
    uv: Vec2,
};

/// Changes `image`, the light of `map` by its lightmap UVs, right beside its seams.
pub fn close(allocator: std.mem.Allocator, map: *const Map, image: *Image) error{OutOfMemory}!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const seams = try find(arena, map, image);
    for (0..rounds) |_| for (seams) |*seam| {
        const lights = [2][3]f32{ seam.sides[0].light(image), seam.sides[1].light(image) };
        const weight = seam.sides[0].weigh() + seam.sides[1].weigh();
        var amount: [3]f32 = undefined;
        for (&amount, lights[0], lights[1]) |*to, a, b| to.* = relax * (b - a) / weight;
        seam.sides[0].add(image, amount);
        for (&amount) |*value| value.* = -value.*;
        seam.sides[1].add(image, amount);
    };
}

fn find(arena: std.mem.Allocator, map: *const Map, image: *const Image) error{OutOfMemory}![]Seam {
    const grid = try gridOf(arena, map);
    var seams: std.ArrayList(Seam) = .empty;
    for (0..map.indices.len / 3) |index| {
        const corners = cornersOf(map, @intCast(index));
        const normal = normalOf(&corners) orelse continue;
        for (0..3) |side| {
            const a = corners[side];
            const b = corners[(side + 1) % 3];
            const length = b.at.sub(a.at).length();
            const count = @ceil(length / step);
            var i: f32 = 0.5;
            while (i < count) : (i += 1) {
                const share = i / count;
                const at = a.at.add(b.at.sub(a.at).scale(share));
                const uv: Vec2 = .{ .x = std.math.lerp(a.uv.x, b.uv.x, share), .y = std.math.lerp(a.uv.y, b.uv.y, share) };
                const beside = grid.get(cellOf(at)) orelse continue;
                for (beside.items) |other| {
                    // Each pair once, from whichever has the edge.
                    if (other == index) continue;
                    const there = uvOn(&cornersOf(map, other), normal, at) orelse continue;
                    const apart = [2]f32{ (there.x - uv.x) * @as(f32, @floatFromInt(image.width)), (there.y - uv.y) * @as(f32, @floatFromInt(image.height)) };
                    if (std.math.hypot(apart[0], apart[1]) < same_place) continue;
                    try seams.append(arena, .{ .sides = .{ .init(image, uv), .init(image, there) } });
                }
            }
        }
    }
    return seams.items;
}

fn cornersOf(map: *const Map, triangle: u32) [3]Corner {
    var corners: [3]Corner = undefined;
    for (&corners, map.indices[triangle * 3 ..][0..3]) |*corner, index| corner.* = .{ .at = map.vertices[index].position, .uv = map.vertices[index].lightmap_uv };
    return corners;
}

fn normalOf(corners: *const [3]Corner) ?Vec3 {
    const out = corners[1].at.sub(corners[0].at).cross(corners[2].at.sub(corners[0].at));
    const length = out.length();
    return if (length < 1e-8) null else out.scale(1 / length);
}

/// Where `at` is in the light of the triangle `corners`; null when that is not there, or turns away from `normal`.
fn uvOn(corners: *const [3]Corner, normal: Vec3, at: Vec3) ?Vec2 {
    const own = normalOf(corners) orelse return null;
    if (own.dot(normal) < turn_most or @abs(at.sub(corners[0].at).dot(own)) > near) return null;
    var shares: [3]f32 = undefined;
    const area = corners[1].at.sub(corners[0].at).cross(corners[2].at.sub(corners[0].at)).dot(own);
    for (&shares, 0..) |*share, i| {
        const a = corners[(i + 1) % 3].at;
        const b = corners[(i + 2) % 3].at;
        const over = b.sub(a).cross(at.sub(a)).dot(own);
        if (over < -near * b.sub(a).length()) return null;
        share.* = over / area;
    }
    var uv: Vec2 = .{ .x = 0, .y = 0 };
    for (corners, shares) |*corner, share| {
        uv.x += share * corner.uv.x;
        uv.y += share * corner.uv.y;
    }
    return uv;
}

/// The triangles that get into each cell, or nearly.
fn gridOf(arena: std.mem.Allocator, map: *const Map) error{OutOfMemory}!Grid {
    var grid: Grid = .empty;
    for (0..map.indices.len / 3) |index| {
        const corners = cornersOf(map, @intCast(index));
        var low = corners[0].at;
        var high = low;
        for (corners[1..]) |*corner| {
            low = .{ .x = @min(low.x, corner.at.x), .y = @min(low.y, corner.at.y), .z = @min(low.z, corner.at.z) };
            high = .{ .x = @max(high.x, corner.at.x), .y = @max(high.y, corner.at.y), .z = @max(high.z, corner.at.z) };
        }
        const apart: Vec3 = .{ .x = near, .y = near, .z = near };
        const first = cellOf(low.sub(apart));
        const last = cellOf(high.add(apart));
        const own = normalOf(&corners) orelse continue;
        var x = first[0];
        while (x <= last[0]) : (x += 1) {
            var y = first[1];
            while (y <= last[1]) : (y += 1) {
                var z = first[2];
                while (z <= last[2]) : (z += 1) {
                    // Large ones that lie aslant miss most of the cells round them.
                    const middle: Vec3 = .{ .x = (@as(f32, @floatFromInt(x)) + 0.5) * cell, .y = (@as(f32, @floatFromInt(y)) + 0.5) * cell, .z = (@as(f32, @floatFromInt(z)) + 0.5) * cell };
                    if (@abs(middle.sub(corners[0].at).dot(own)) > cell) continue;
                    const entry = try grid.getOrPutValue(arena, .{ x, y, z }, .empty);
                    try entry.value_ptr.append(arena, @intCast(index));
                }
            }
        }
    }
    return grid;
}

fn cellOf(at: Vec3) Cell {
    return .{ @intFromFloat(@floor(at.x / cell)), @intFromFloat(@floor(at.y / cell)), @intFromFloat(@floor(at.z / cell)) };
}

const testing = std.testing;

/// Two floors 4 m wide side by side along x, each with 8 by 8 texels of its own, the second one turned up by `slope`.
const TestFloors = struct {
    vertices: [8]core.map_format.Vertex,
    texels: [16 * 8][4]f32,

    const indices = [_]u32{ 0, 2, 1, 0, 3, 2, 4, 6, 5, 4, 7, 6 };

    /// Both have a shadow over a half, whose edge is off by a texel between them.
    fn init(slope: f32) TestFloors {
        var floors: TestFloors = undefined;
        for (0..2) |floor| for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }, 0..) |at, i| {
            const x = 4 * (@as(f32, @floatFromInt(floor)) + at[0]);
            // From the middles of the second texels, for each to have a border.
            const u = (@as(f32, @floatFromInt(floor * 8)) + 1.5 + 5 * at[0]) / 16;
            floors.vertices[floor * 4 + i] = .{ .position = .{ .x = x, .y = slope * @max(x - 4, 0), .z = 4 * at[1] }, .normal = .{ .x = 0, .y = 1, .z = 0 }, .uv = .{ .x = 0, .y = 0 }, .lightmap_uv = .{ .x = u, .y = (1.5 + 5 * at[1]) / 8 } };
        };
        for (&floors.texels, 0..) |*texel, i| {
            const edge: usize = if (i % 16 < 8) 3 else 4;
            texel.* = if (i / 16 < edge) .{ 0.2, 0.2, 0.1, 1 } else .{ 1, 1, 0.8, 1 };
        }
        return floors;
    }

    fn map(floors: *const TestFloors) Map {
        return .{ .vertices = &floors.vertices, .indices = &indices };
    }

    fn image(floors: *TestFloors) Image {
        return .{ .width = 16, .height = 8, .texels = &floors.texels };
    }

    /// The most that both sides differ by along the seam.
    fn off(floors: *TestFloors) f32 {
        const shown = floors.image();
        var most: f32 = 0;
        for (0..41) |i| {
            const v = (1.5 + 5 * @as(f32, @floatFromInt(i)) / 40) / 8;
            const a = Spot.init(&shown, .{ .x = 6.5 / 16.0, .y = v }).light(&shown);
            const b = Spot.init(&shown, .{ .x = 9.5 / 16.0, .y = v }).light(&shown);
            for (a, b) |left, right| most = @max(most, @abs(left - right));
        }
        return most;
    }
};

test "a shadow that jumps where two floors meet goes on, and stays as it was away from there" {
    for ([_]f32{ 0, 0.5 }) |slope| {
        var floors: TestFloors = .init(slope);
        const before = floors.texels;
        const first = floors.off();
        try testing.expect(first > 0.4);
        var image = floors.image();
        try close(testing.allocator, &floors.map(), &image);
        try testing.expect(floors.off() < 0.05 * first);
        for (before, floors.texels, 0..) |was, now, i| {
            const column = i % 16;
            if (column >= 4 and column < 12) continue;
            try testing.expectEqual(was, now);
        }
    }
}

test "what stands up from a floor keeps light of its own" {
    var floors: TestFloors = .init(5);
    const before = floors.texels;
    var image = floors.image();
    try close(testing.allocator, &floors.map(), &image);
    try testing.expectEqualSlices([4]f32, &before, &floors.texels);
}
