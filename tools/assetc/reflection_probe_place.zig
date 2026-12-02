//! Places a map's reflection probes with no authoring: one at capture
//! height over the floor of each open space, its box fitted to the walls
//! around it, so a hall, a room, or a stretch of corridor each gets one.
//! Floors are found by dropping rays on a grid; each spot's box comes from
//! rays traced all around it; the most open spots are kept first, and a
//! spot inside a kept box (a hand-placed one included) adds nothing.
//! Results are the same on every run.

const std = @import("std");
const core = @import("core");
const Bvh = @import("Bvh.zig");
const format = core.map_format;
const Vec3 = core.math.Vec3;

/// How probes are placed. Defaults suit a CS-sized map.
pub const Params = struct {
    /// Distance between the floor rays, m.
    spacing: f32 = 2,
    /// How high over the floor a probe sits, m; about eye height.
    capture_height: f32 = 1.6,
    /// Open space over a floor it needs to count, m.
    clearance_min: f32 = 1.8,
    /// A floor tilts at most this far from level, as the cosine of the angle.
    floor_cos_min: f32 = 0.7,
    /// Rays traced around a spot to fit its box.
    rays: u16 = 256,
    /// How far a box reaches where rays find nothing (the sky), m.
    reach_max: f32 = 48,
    probes_max: u32 = 64,
    /// `ReflectionProbe.blend_distance` of placed probes, m.
    blend_distance: f32 = 1,
};

/// What placement reads.
pub const Input = struct {
    /// The render mesh's vertices and triangles, front faces wound as `format.Surface` says.
    positions: []const Vec3,
    triangles: []const [3]u32,
    bvh: *const Bvh,
    /// Probes placed by hand; their boxes are already covered.
    placed: []const format.ReflectionProbe = &.{},
};

/// The placed probes, without those of `input.placed`, most open first;
/// owned by the caller.
pub fn place(allocator: std.mem.Allocator, input: Input, params: Params) error{OutOfMemory}![]format.ReflectionProbe {
    if (input.positions.len == 0) return &.{};
    const spots = try floorSpots(allocator, input, params);
    defer allocator.free(spots);

    const candidates = try allocator.alloc(format.ReflectionProbe, spots.len);
    defer allocator.free(candidates);
    const directions = try sphereDirections(allocator, params.rays);
    defer allocator.free(directions);
    for (candidates, spots) |*candidate, spot| candidate.* = fitBox(input, directions, spot, params);

    const order = try allocator.alloc(u32, candidates.len);
    defer allocator.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.sort.pdq(u32, order, candidates, moreOpen);

    var kept: std.ArrayList(format.ReflectionProbe) = .empty;
    errdefer kept.deinit(allocator);
    for (order) |i| {
        if (kept.items.len == params.probes_max) break;
        const candidate = candidates[i];
        if (coveredBy(input.placed, candidate.position) or coveredBy(kept.items, candidate.position)) continue;
        try kept.append(allocator, candidate);
    }
    return kept.toOwnedSlice(allocator);
}

/// Points at capture height over every floor under the grid, top floors first per column.
fn floorSpots(allocator: std.mem.Allocator, input: Input, params: Params) error{OutOfMemory}![]Vec3 {
    var low = input.positions[0];
    var high = low;
    for (input.positions) |p| {
        low = .{ .x = @min(low.x, p.x), .y = @min(low.y, p.y), .z = @min(low.z, p.z) };
        high = .{ .x = @max(high.x, p.x), .y = @max(high.y, p.y), .z = @max(high.z, p.z) };
    }
    const down: Vec3 = .{ .x = 0, .y = -1, .z = 0 };
    const up: Vec3 = .{ .x = 0, .y = 1, .z = 0 };
    const nudge = 1e-3;
    var spots: std.ArrayList(Vec3) = .empty;
    errdefer spots.deinit(allocator);
    var x = low.x + params.spacing / 2;
    while (x <= high.x) : (x += params.spacing) {
        var z = low.z + params.spacing / 2;
        while (z <= high.z) : (z += params.spacing) {
            var origin: Vec3 = .{ .x = x, .y = high.y + 1, .z = z };
            while (input.bvh.intersect(origin, down, origin.y - low.y + 1)) |hit| {
                const floor = origin.add(down.scale(hit.t));
                origin = floor.add(down.scale(nudge));
                if (faceNormal(input, hit.triangle).y < params.floor_cos_min) continue;
                const start = floor.add(up.scale(nudge));
                const headroom = if (input.bvh.intersect(start, up, params.reach_max)) |ceiling| ceiling.t else params.reach_max;
                if (headroom < params.clearance_min) continue;
                try spots.append(allocator, floor.add(up.scale(@min(params.capture_height, headroom / 2))));
            }
        }
    }
    return spots.toOwnedSlice(allocator);
}

/// A probe at `spot` whose box reaches, along each axis, the median
/// distance to the surfaces facing back along it that rays near that axis
/// hit: the walls, floor, and ceiling, whatever else is in the way.
fn fitBox(input: Input, directions: []const Vec3, spot: Vec3, params: Params) format.ReflectionProbe {
    const cone_cos = @cos(std.math.pi / 4.0);
    var reaches: [6][64]f32 = undefined;
    var counts: [6]u8 = @splat(0);
    for (directions) |d| {
        const hit = input.bvh.intersect(spot, d, params.reach_max) orelse continue;
        const normal = faceNormal(input, hit.triangle);
        const components = [3]f32{ d.x, d.y, d.z };
        const facing = [3]f32{ normal.x, normal.y, normal.z };
        for (components, facing, 0..) |c, n, axis| {
            const side = axis * 2 + @intFromBool(c < 0);
            if (@abs(c) < cone_cos or counts[side] == reaches[side].len) continue;
            if (n * std.math.sign(c) > -cone_cos) continue;
            reaches[side][counts[side]] = hit.t * @abs(c);
            counts[side] += 1;
        }
    }
    var reach: [6]f32 = undefined;
    for (&reach, &reaches, counts) |*r, *side, count| {
        if (count == 0) {
            r.* = params.reach_max;
            continue;
        }
        const values = side[0..count];
        std.sort.pdq(f32, values, {}, std.sort.asc(f32));
        r.* = values[count / 2];
    }
    return .{
        .position = spot,
        .box_min = .{ .x = spot.x - reach[1], .y = spot.y - reach[3], .z = spot.z - reach[5] },
        .box_max = .{ .x = spot.x + reach[0], .y = spot.y + reach[2], .z = spot.z + reach[4] },
        .blend_distance = params.blend_distance,
    };
}

fn moreOpen(candidates: []const format.ReflectionProbe, a: u32, b: u32) bool {
    const va = volume(candidates[a]);
    const vb = volume(candidates[b]);
    return if (va != vb) va > vb else a < b;
}

fn volume(probe: format.ReflectionProbe) f32 {
    const size = probe.box_max.sub(probe.box_min);
    return size.x * size.y * size.z;
}

fn coveredBy(probes: []const format.ReflectionProbe, point: Vec3) bool {
    for (probes) |probe| {
        if (point.x >= probe.box_min.x and point.y >= probe.box_min.y and point.z >= probe.box_min.z and
            point.x <= probe.box_max.x and point.y <= probe.box_max.y and point.z <= probe.box_max.z) return true;
    }
    return false;
}

fn faceNormal(input: Input, triangle: u32) Vec3 {
    const t = input.triangles[triangle];
    const a = input.positions[t[0]];
    const n = input.positions[t[1]].sub(a).cross(input.positions[t[2]].sub(a));
    const length = n.length();
    return if (length > 0) n.scale(1 / length) else .zero;
}

/// `count` directions spread evenly over the sphere (a Fibonacci spiral).
fn sphereDirections(allocator: std.mem.Allocator, count: u16) error{OutOfMemory}![]Vec3 {
    const directions = try allocator.alloc(Vec3, count);
    const golden_angle = std.math.pi * (3 - @sqrt(5.0));
    for (directions, 0..) |*d, i| {
        const y = 1 - (@as(f32, @floatFromInt(i)) + 0.5) * 2 / @as(f32, @floatFromInt(count));
        const radius = @sqrt(1 - y * y);
        const angle = golden_angle * @as(f32, @floatFromInt(i));
        d.* = .{ .x = @cos(angle) * radius, .y = y, .z = @sin(angle) * radius };
    }
    return directions;
}

const testing = std.testing;

/// The inside of boxes: each face's front looks into its box.
const TestRooms = struct {
    positions: std.ArrayList(Vec3) = .empty,
    triangles: std.ArrayList([3]u32) = .empty,

    fn deinit(rooms: *TestRooms) void {
        rooms.positions.deinit(testing.allocator);
        rooms.triangles.deinit(testing.allocator);
    }

    fn add(rooms: *TestRooms, low: Vec3, high: Vec3) !void {
        const first: u32 = @intCast(rooms.positions.items.len);
        for (0..8) |corner| {
            try rooms.positions.append(testing.allocator, .{
                .x = if (corner & 1 == 0) low.x else high.x,
                .y = if (corner & 2 == 0) low.y else high.y,
                .z = if (corner & 4 == 0) low.z else high.z,
            });
        }
        // Corners by bit (x, y, z); each quad is wound to face into the box.
        const quads = [_][4]u32{
            .{ 0, 4, 6, 2 }, .{ 1, 3, 7, 5 }, // -X, +X walls
            .{ 0, 1, 5, 4 }, .{ 2, 6, 7, 3 }, // floor, ceiling
            .{ 0, 2, 3, 1 }, .{ 4, 5, 7, 6 }, // -Z, +Z walls
        };
        for (quads) |q| {
            try rooms.triangles.append(testing.allocator, .{ first + q[0], first + q[2], first + q[1] });
            try rooms.triangles.append(testing.allocator, .{ first + q[0], first + q[3], first + q[2] });
        }
    }

    fn placeIn(rooms: *const TestRooms, placed: []const format.ReflectionProbe, params: Params) ![]format.ReflectionProbe {
        var bvh: Bvh = try .init(testing.allocator, rooms.positions.items, rooms.triangles.items);
        defer bvh.deinit(testing.allocator);
        return place(testing.allocator, .{ .positions = rooms.positions.items, .triangles = rooms.triangles.items, .bvh = &bvh, .placed = placed }, params);
    }
};

fn expectNear(expected: Vec3, actual: Vec3, tolerance: f32) !void {
    try testing.expectApproxEqAbs(expected.x, actual.x, tolerance);
    try testing.expectApproxEqAbs(expected.y, actual.y, tolerance);
    try testing.expectApproxEqAbs(expected.z, actual.z, tolerance);
}

test "a closed room gets one probe at capture height with its box on the walls" {
    var rooms: TestRooms = .{};
    defer rooms.deinit();
    try rooms.add(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 10, .y = 4, .z = 6 });
    const probes = try rooms.placeIn(&.{}, .{});
    defer testing.allocator.free(probes);
    try testing.expectEqual(1, probes.len);
    try testing.expectApproxEqAbs(1.6, probes[0].position.y, 1e-4);
    try expectNear(.{ .x = 0, .y = 0, .z = 0 }, probes[0].box_min, 0.05);
    try expectNear(.{ .x = 10, .y = 4, .z = 6 }, probes[0].box_max, 0.05);
}

test "two separate rooms get a probe each, and a low space none" {
    var rooms: TestRooms = .{};
    defer rooms.deinit();
    try rooms.add(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 6, .y = 3, .z = 6 });
    try rooms.add(.{ .x = 20, .y = 0, .z = 0 }, .{ .x = 26, .y = 3, .z = 6 });
    try rooms.add(.{ .x = 40, .y = 0, .z = 0 }, .{ .x = 46, .y = 1, .z = 6 });
    const probes = try rooms.placeIn(&.{}, .{});
    defer testing.allocator.free(probes);
    try testing.expectEqual(2, probes.len);
    for (probes) |probe| try testing.expect(probe.position.x < 26);
    try testing.expect((probes[0].position.x < 6) != (probes[1].position.x < 6));
}

test "a room inside a hand-placed probe's box gets none of its own" {
    var rooms: TestRooms = .{};
    defer rooms.deinit();
    try rooms.add(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 6, .y = 3, .z = 6 });
    const placed = [_]format.ReflectionProbe{.{
        .position = .{ .x = 3, .y = 1.5, .z = 3 },
        .box_min = .{ .x = -1, .y = -1, .z = -1 },
        .box_max = .{ .x = 7, .y = 4, .z = 7 },
        .blend_distance = 0.5,
    }};
    const probes = try rooms.placeIn(&placed, .{});
    defer testing.allocator.free(probes);
    try testing.expectEqual(0, probes.len);
}

test "placement stops at the most probes allowed, keeping the most open" {
    var rooms: TestRooms = .{};
    defer rooms.deinit();
    try rooms.add(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 4, .y = 3, .z = 4 });
    try rooms.add(.{ .x = 10, .y = 0, .z = 0 }, .{ .x = 20, .y = 3, .z = 10 });
    const probes = try rooms.placeIn(&.{}, .{ .probes_max = 1 });
    defer testing.allocator.free(probes);
    try testing.expectEqual(1, probes.len);
    try testing.expect(probes[0].position.x > 10);
}
