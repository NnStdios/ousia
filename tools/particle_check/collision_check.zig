//! Checks `shaders/particle_collision.slang`, compiled to C++, over grids
//! from the engine's `CollisionGrid`: that particles stop where the
//! triangles are, however long a frame is, and go with what moves.

const std = @import("std");
const core = @import("core");
const CollisionGrid = @import("CollisionGrid");
const particle_check = @import("particle_check.zig");

const testing = std.testing;
const Pose = core.math.Pose;
const Quat = core.math.Quat;
const State = particle_check.State;
const Vec3 = core.math.Vec3;
const run = particle_check.particle_check_run;

/// Must match `ParticleKind` in `shaders/particle_model.slang`.
pub const Kind = extern struct {
    color_start: [4]f32 = @splat(1),
    color_end: [4]f32 = @splat(1),
    gravity: f32 = 9.8,
    drag: f32 = 0,
    texture: u32 = 0,
    additive: u32 = 0,
    collides: u32 = 1,
    bounce: f32 = 0.3,
    friction: f32 = 0.5,
    weather: u32 = 0,
    center: Vec3 = .zero,
    reach: f32 = 0,
    wind: Vec3 = .zero,
    landed_seconds: f32 = 0,
    light: [3]f32 = @splat(0),
    has_light: u32 = 0,
    fade_reach: f32 = 0,
    fade_exponent: f32 = 1,
    standoff: f32 = 0,
    appear_share: f32 = 0,
    streak_seconds: f32 = 0,
    landed_growth: f32 = 1,
    padding: [2]u32 = @splat(0),
};

/// Must match `CollisionGrid` in `shaders/particle_collision.slang`.
pub const Grid = extern struct {
    cells: [*]const CollisionGrid.Cell,
    references: [*]const u32,
    triangles: [*]const CollisionGrid.Triangle,
    cell_size: f32,
    padding: u32 = 0,
    low: Vec3,
    padding_2: u32 = 0,
    counts: [3]u32,
    padding_3: u32 = 0,

    pub fn of(grid: *const CollisionGrid) Grid {
        return .{ .cells = grid.cells.ptr, .references = grid.references.ptr, .triangles = grid.triangles.ptr, .cell_size = grid.cell_size, .low = grid.low, .counts = grid.counts };
    }
};

/// Must match `CollisionShape` in `shaders/particle_collision.slang`.
pub const Shape = extern struct {
    rotation_before: Quat = .identity,
    rotation: Quat = .identity,
    position_before: Vec3 = .zero,
    form: u32,
    position: Vec3 = .zero,
    padding: f32 = 0,
    half_size: Vec3 = .zero,
    padding_2: f32 = 0,
    middle: Vec3 = .zero,
    reach: f32 = 1e3,

    pub const sphere = 0;
    pub const box = 1;
    /// The one after the map's.
    pub const second_grid = 2;

    pub fn move(shape: *Shape, before: Pose, now: Pose) void {
        shape.rotation_before = before.rotation;
        shape.position_before = before.position;
        shape.rotation = now.rotation;
        shape.position = now.position;
    }
};

/// Must match `ParticleWorld` in `shaders/particle_collision.slang`.
pub const World = extern struct {
    grids: [*]const Grid,
    shapes: ?[*]const Shape = null,
    shape_count: u32 = 0,
    seconds: f32 = 0,
};

/// A mesh put together from boxes and single triangles.
pub const Builder = struct {
    vertices: std.ArrayList(Vec3) = .empty,
    triangles: std.ArrayList([3]u32) = .empty,

    const gpa = testing.allocator;

    pub fn deinit(builder: *Builder) void {
        builder.vertices.deinit(gpa);
        builder.triangles.deinit(gpa);
    }

    pub fn grid(builder: *const Builder) !CollisionGrid {
        return .init(gpa, .{ .vertices = builder.vertices.items, .triangles = builder.triangles.items });
    }

    /// Solid from `low` to `high`.
    pub fn box(builder: *Builder, low: Vec3, high: Vec3) !void {
        const first = try builder.corners(low, high);
        for (box_sides ++ box_top) |face| try builder.triangles.append(gpa, .{ first + face[0], first + face[1], first + face[2] });
    }

    /// Air from `low` to `high` in solid that has no other surface, as maps of brushes are.
    pub fn room(builder: *Builder, low: Vec3, high: Vec3, top: enum { ceiling, open }) !void {
        const first = try builder.corners(low, high);
        for (box_sides) |face| try builder.triangles.append(gpa, .{ first + face[0], first + face[2], first + face[1] });
        if (top == .ceiling) for (box_top) |face| try builder.triangles.append(gpa, .{ first + face[0], first + face[2], first + face[1] });
    }

    /// Of a box, facing out: all but the top, and the top.
    const box_sides = [_][3]u32{ .{ 0, 2, 1 }, .{ 1, 2, 3 }, .{ 4, 5, 6 }, .{ 5, 7, 6 }, .{ 0, 4, 2 }, .{ 2, 4, 6 }, .{ 1, 3, 5 }, .{ 3, 7, 5 }, .{ 0, 1, 4 }, .{ 1, 5, 4 } };
    const box_top = [_][3]u32{ .{ 2, 6, 3 }, .{ 3, 6, 7 } };

    /// The number of the first of the eight added.
    fn corners(builder: *Builder, low: Vec3, high: Vec3) !u32 {
        const first: u32 = @intCast(builder.vertices.items.len);
        for (0..8) |i| try builder.vertices.append(gpa, .{
            .x = if (i & 1 == 0) low.x else high.x,
            .y = if (i & 2 == 0) low.y else high.y,
            .z = if (i & 4 == 0) low.z else high.z,
        });
        return first;
    }

    fn triangle(builder: *Builder, a: Vec3, b: Vec3, c: Vec3) !void {
        const first: u32 = @intCast(builder.vertices.items.len);
        try builder.vertices.appendSlice(gpa, &.{ a, b, c });
        try builder.triangles.append(gpa, .{ first, first + 1, first + 2 });
    }
};

pub fn v(x: f32, y: f32, z: f32) Vec3 {
    return .{ .x = x, .y = y, .z = z };
}

pub fn vec(xyz: [3]f32) Vec3 {
    return .{ .x = xyz[0], .y = xyz[1], .z = xyz[2] };
}

pub fn particle(position: Vec3, velocity: Vec3) State {
    return .{ .position = .{ position.x, position.y, position.z }, .age = 0, .velocity = .{ velocity.x, velocity.y, velocity.z }, .lifetime = 1e6, .rotation = 0, .spin = 0, .sizes = 0, .kind = 0 };
}

fn randomPoint(random: std.Random, low: Vec3, high: Vec3) Vec3 {
    return .{ .x = std.math.lerp(low.x, high.x, random.float(f32)), .y = std.math.lerp(low.y, high.y, random.float(f32)), .z = std.math.lerp(low.z, high.z, random.float(f32)) };
}

fn step(states: []State, kind: Kind, world: World, seconds: f32, steps: u32) void {
    run(.collide, @intCast(states.len), &.{ .particles = states.ptr, .kinds = &kind, .world = &world, .numbers = .{ steps, 0 }, .motion = .{ 0, 0, seconds } });
}

const Trace = struct { share: f32, normal: Vec3, hit: bool };

fn trace(world: World, from: Vec3, path: Vec3) Trace {
    var state = particle(from, path);
    var hit: u32 = 0;
    run(.trace, 1, &.{ .particles = (&state)[0..1], .results = (&hit)[0..1], .world = &world });
    return .{ .share = state.age, .normal = vec(state.velocity), .hit = hit == 1 };
}

/// How far along `path` the nearest front face is, by testing them all,
/// each reaching `grown` m past its edges. One up to 1 mm behind `from` is met at once.
fn bruteForce(triangles: []const CollisionGrid.Triangle, from: Vec3, path: Vec3, grown: f32) ?f32 {
    var best: ?f32 = null;
    for (triangles) |t| {
        const height = t.normal().dot(from.sub(t.corner));
        const approach = -t.normal().dot(path);
        if (approach <= 0 or height < -0.001 or height > approach) continue;
        const share = @max(height, 0) / approach;
        const at = from.add(path.scale(share));
        const corners = [_]Vec3{ t.corner, t.corner.add(t.edge_b), t.corner.add(t.edge_c) };
        const is_inside = for (corners, 0..) |corner, i| {
            const edge = corners[(i + 1) % 3].sub(corner);
            if (t.normal().dot(edge.cross(at.sub(corner))) < -grown * edge.length()) break false;
        } else true;
        if (is_inside) best = @min(best orelse share, share);
    }
    return best;
}

test "a path meets the triangle a search through all of them finds" {
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var hits: usize = 0;
    for ([_]f32{ 0.3, 2, 9 }) |size| {
        var soup: Builder = .{};
        defer soup.deinit();
        for (0..300) |_| {
            const middle = randomPoint(random, v(-8, -4, -8), v(8, 4, 8));
            var corners: [3]Vec3 = undefined;
            for (&corners) |*corner| corner.* = middle.add(randomPoint(random, v(-size, -size, -size), v(size, size, size)));
            try soup.triangle(corners[0], corners[1], corners[2]);
        }
        var grid = try soup.grid();
        defer grid.deinit(testing.allocator);
        const world: World = .{ .grids = &.{Grid.of(&grid)} };
        for (0..4000) |i| {
            const from = randomPoint(random, v(-11, -7, -11), v(11, 7, 11));
            var path = randomPoint(random, v(-9, -9, -9), v(9, 9, 9)).scale(random.float(f32));
            // Along the cells' own edges too.
            if (i % 4 == 0) path.x = 0;
            if (i % 8 == 0) path.z = 0;
            const found = trace(world, from, path);
            var expected = bruteForce(grid.triangles, from, path, 0);
            // Right on an edge, where a triangle reaches a little past it.
            if ((expected == null) == found.hit) expected = bruteForce(grid.triangles, from, path, 2e-4);
            try testing.expectEqual(expected != null, found.hit);
            const share = expected orelse {
                try testing.expectEqual(1, found.share);
                continue;
            };
            hits += 1;
            // Stopped a millimetre off the surface, not at it.
            const back = 0.001 / @abs(found.normal.dot(path));
            try testing.expectApproxEqAbs(@max(share - back, 0), found.share, 1e-3 * (1 + back));
        }
    }
    try testing.expect(hits > 2000);
}

test "a path longer than what is looked into ends before what was not" {
    var walls: Builder = .{};
    defer walls.deinit();
    // Never empty along the way, and a wall at the end.
    for (0..100) |i| try walls.box(v(@floatFromInt(i), 1.2, 0), v(@as(f32, @floatFromInt(i)) + 0.5, 1.4, 1));
    try walls.box(v(90, -1, -1), v(91, 1, 2));
    var grid = try walls.grid();
    defer grid.deinit(testing.allocator);
    const world: World = .{ .grids = &.{Grid.of(&grid)} };
    const far = trace(world, v(0.2, 0.5, 0.5), v(99, 0, 0));
    try testing.expect(!far.hit and far.share * 99 > 25 and far.share * 99 < 90);
    var states = [_]State{particle(v(0.2, 0.5, 0.5), v(990, 0, 0))};
    step(&states, .{ .gravity = 0, .bounce = 0 }, world, 0.1, 8);
    try testing.expectApproxEqAbs(89.999, states[0].position[0], 1e-3);
}

test "a hit past the cells looked into does not hide what is before it" {
    var yard: Builder = .{};
    defer yard.deinit();
    // The floor's triangles are in every cell of the way, so its far hit is found in the first.
    try yard.box(v(0, -1, 0), v(100, 0, 4));
    try yard.box(v(50, 0, 0), v(50.5, 3, 4));
    var grid = try yard.grid();
    defer grid.deinit(testing.allocator);
    const world: World = .{ .grids = &.{Grid.of(&grid)} };
    var states = [_]State{particle(v(0.2, 0.5, 2), v(80, -0.6, 0))};
    step(&states, .{ .gravity = 0, .bounce = 0, .friction = 0 }, world, 1, 1);
    try testing.expect(states[0].position[0] < 50);
    step(&states, .{ .gravity = 0, .bounce = 0, .friction = 0 }, world, 1, 3);
    try testing.expectApproxEqAbs(49.999, states[0].position[0], 1e-3);
}

/// A floor of 12 by 12 m, its top at 0, and a roof of 6 by 6 m 3 m over it on two 3 cm walls, open at the other sides.
pub fn shed(builder: *Builder) !void {
    try builder.box(v(-6, -1, -6), v(6, 0, 6));
    try builder.box(v(-3, 3, -3), v(3, 3.03, 3));
    try builder.box(v(-3, 0, -3), v(-2.97, 3, 3));
    try builder.box(v(-3, 0, -3), v(3, 3, -2.97));
}

test "rain lands on a roof and on the floor, and none gets under the roof through it" {
    var builder: Builder = .{};
    defer builder.deinit();
    try shed(&builder);
    var grid = try builder.grid();
    defer grid.deinit(testing.allocator);
    const world: World = .{ .grids = &.{Grid.of(&grid)} };
    var prng: std.Random.DefaultPrng = .init(9);
    const random = prng.random();
    var states: [2000]State = undefined;
    for ([_]u32{ 2, 10, 60, 1000 }) |rate| {
        for (&states) |*state| state.* = particle(randomPoint(random, v(-3, 4, -3), v(3, 9, 3)), v(0, -20 * random.float(f32), 0));
        step(&states, .{ .bounce = 0 }, world, 1 / @as(f32, @floatFromInt(rate)), 2 * rate);
        for (states) |state| {
            const at = vec(state.position);
            try testing.expect(at.y >= 3.03 and at.y <= 3.0321);
        }
        for (&states) |*state| state.* = particle(randomPoint(random, v(3.01, 4, -5.9), v(5.9, 9, 5.9)), v(0, -20 * random.float(f32), 0));
        step(&states, .{ .bounce = 0 }, world, 1 / @as(f32, @floatFromInt(rate)), 2 * rate);
        for (states) |state| try testing.expect(state.position[1] >= 0 and state.position[1] <= 0.0011);
    }
}

test "sparks inside closed walls 3 cm thick stay in, at any speed and frame rate" {
    var builder: Builder = .{};
    defer builder.deinit();
    const inner = 1.5;
    const outer = inner + 0.03;
    // Six walls that overlap at the edges, far from the origin, where positions are coarse.
    const middle = v(210.3, 35.7, -480.1);
    for (0..3) |axis| for ([_]f32{ -outer, inner }) |side| {
        var low: [3]f32 = @splat(-outer);
        var high: [3]f32 = @splat(outer);
        low[axis] = side;
        high[axis] = side + 0.03;
        try builder.box(middle.add(vec(low)), middle.add(vec(high)));
    };
    var grid = try builder.grid();
    defer grid.deinit(testing.allocator);
    const world: World = .{ .grids = &.{Grid.of(&grid)} };
    var prng: std.Random.DefaultPrng = .init(21);
    const random = prng.random();
    var states: [1000]State = undefined;
    for ([_]f32{ 0.1, 1.0 / 60.0, 0.001 }) |seconds| for ([_]f32{ 5, 20, 300 }) |speed| for ([_]f32{ 0, 0.5, 1 }) |bounce| {
        for (&states) |*state| state.* = particle(middle, randomPoint(random, v(-1, -1, -1), v(1, 1, 1)).normalized().scale(speed));
        step(&states, .{ .bounce = bounce, .friction = bounce / 2 }, world, seconds, @min(1000, @as(u32, @round(3 / seconds))));
        for (states) |state| {
            const off = vec(state.position).sub(middle);
            try testing.expect(@max(@abs(off.x), @abs(off.y), @abs(off.z)) <= inner + 1e-3);
        }
    };
}

test "nothing slips between triangles that share an edge or a corner" {
    var builder: Builder = .{};
    defer builder.deinit();
    // A fan of thin triangles around a point, no two in one plane.
    const count = 24;
    const tip = v(300.1, 7.3, 150.7);
    var rim: [count]Vec3 = undefined;
    for (&rim, 0..) |*corner, i| {
        const angle = @as(f32, @floatFromInt(i)) / count * std.math.tau;
        corner.* = tip.add(v(3 * @cos(angle), if (i % 2 == 0) -0.4 else -0.9, 3 * @sin(angle)));
    }
    for (rim, 0..) |corner, i| try builder.triangle(tip, rim[(i + 1) % count], corner);
    var grid = try builder.grid();
    defer grid.deinit(testing.allocator);
    const world: World = .{ .grids = &.{Grid.of(&grid)} };
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    try testing.expect(trace(world, tip.add(v(0, 1, 0)), v(0, -3, 0)).hit);
    for (rim) |corner| for (0..500) |_| {
        const on_edge = tip.add(corner.sub(tip).scale(random.float(f32) * 0.999));
        const from = on_edge.add(v(0, 2, 0)).add(randomPoint(random, v(-1, 0, -1), v(1, 1, 1)));
        try testing.expect(trace(world, from, on_edge.sub(from).scale(1.5)).hit);
    };
}

/// A slope rising `degrees` along x, wide and long.
fn slope(builder: *Builder, degrees: f32) !void {
    const rise = 10 * @tan(std.math.degreesToRadians(degrees));
    try builder.triangle(v(-10, -rise, -10), v(-10, -rise, 10), v(10, rise, -10));
    try builder.triangle(v(10, rise, -10), v(-10, -rise, 10), v(10, rise, 10));
}

test "a particle rests on a slope its grip holds it on, and slides alike down a steeper one at any frame rate" {
    for ([_]f32{ 20, 40 }) |degrees| {
        var builder: Builder = .{};
        defer builder.deinit();
        try slope(&builder, degrees);
        var grid = try builder.grid();
        defer grid.deinit(testing.allocator);
        const world: World = .{ .grids = &.{Grid.of(&grid)} };
        const radians = std.math.degreesToRadians(degrees);
        for ([_]u32{ 20, 60, 1000 }) |rate| {
            var states = [_]State{particle(v(0, 0.001, 0), v(0, 0, 0))};
            step(&states, .{}, world, 1 / @as(f32, @floatFromInt(rate)), rate);
            const at = vec(states[0].position);
            const above = (at.y - at.x * @tan(radians)) * @cos(radians);
            try testing.expect(above > -1e-4 and above < 1.1e-3);
            // tan(26.6 deg) is the friction of 0.5.
            const slid = 0.5 * 9.8 * @max(0, @sin(radians) - 0.5 * @cos(radians));
            try testing.expectApproxEqAbs(slid, @sqrt(at.x * at.x + at.y * at.y), 0.003 + slid * 1.2 / @as(f32, @floatFromInt(rate)));
        }
    }
}

test "a bounce keeps its share of the speed, and the bounces end" {
    var builder: Builder = .{};
    defer builder.deinit();
    try builder.box(v(-5, -1, -5), v(5, 0, 5));
    var grid = try builder.grid();
    defer grid.deinit(testing.allocator);
    const world: World = .{ .grids = &.{Grid.of(&grid)} };
    var states = [_]State{particle(v(0, 0.0505, 0), v(4, -5, 0))};
    step(&states, .{ .gravity = 0, .bounce = 0.4, .friction = 0.25 }, world, 0.01, 2);
    // Friction takes 0.25 m/s for each of the 5 + 2 the surface pushes back with.
    try testing.expectApproxEqAbs(2, states[0].velocity[1], 1e-5);
    try testing.expectApproxEqAbs(4 - 0.25 * 7, states[0].velocity[0], 1e-5);
    for ([_]u32{ 10, 60, 1000 }) |rate| {
        states = .{particle(v(0, 2, 0), v(1, 0, 0))};
        step(&states, .{}, world, 1 / @as(f32, @floatFromInt(rate)), 4 * rate);
        try testing.expect(states[0].position[1] <= 0.0011 and states[0].position[1] >= 0);
        try testing.expectEqual(0, vec(states[0].velocity).length());
    }
}

test "a particle that starts inside a wall leaves through its back" {
    var builder: Builder = .{};
    defer builder.deinit();
    try builder.box(v(-3, 0, -3), v(3, 0.5, 3));
    try builder.box(v(-5, -2, -5), v(5, -1, 5));
    var grid = try builder.grid();
    defer grid.deinit(testing.allocator);
    const world: World = .{ .grids = &.{Grid.of(&grid)} };
    var states = [_]State{particle(v(0.4, 0.2, 0.3), v(0, 0, 0))};
    step(&states, .{}, world, 1.0 / 60.0, 180);
    try testing.expect(states[0].position[1] >= -1 and states[0].position[1] <= -0.9989);
}

/// A platform 2 by 2 m and 0.2 m high, its top at its origin.
fn platform(builder: *Builder) !void {
    try builder.box(v(-1, -0.2, -1), v(1, 0, 1));
}

test "a lift carries what rests on it up and down, and a sideways platform what lies on it" {
    var builder: Builder = .{};
    defer builder.deinit();
    try platform(&builder);
    var lift = try builder.grid();
    defer lift.deinit(testing.allocator);
    const grids = [_]Grid{ .of(&.{}), .of(&lift) };
    for ([_]Vec3{ v(0, 1.5, 0), v(0, -1.5, 0), v(2, 0, 0) }) |velocity| for ([_]u32{ 10, 60, 1000 }) |rate| {
        const seconds = 1 / @as(f32, @floatFromInt(rate));
        var shape: Shape = .{ .form = Shape.second_grid };
        var states = [_]State{ particle(v(0.3, 0.5, 0.2), .zero), particle(v(-0.5, 0.001, 0.9), .zero) };
        var place: Vec3 = .zero;
        for (0..3 * rate) |i| {
            const before = place;
            // Waits a second, for the first particle to land.
            if (i >= rate) place = place.add(velocity.scale(seconds));
            shape.move(.{ .position = before }, .{ .position = place });
            step(&states, .{ .bounce = 0 }, .{ .grids = &grids, .shapes = (&shape)[0..1], .shape_count = 1, .seconds = seconds }, seconds, 1);
        }
        for (states, [_]Vec3{ v(0.3, 0, 0.2), v(-0.5, 0, 0.9) }) |state, spot| {
            const off = vec(state.position).sub(place).sub(spot);
            try testing.expect(off.y >= 0 and off.y < 0.0025);
            // It slips until friction has brought it to speed, over 2^2 / (2 * 0.5 * 9.8) m.
            const slip: f32 = if (velocity.x > 0) 0.65 else 0.002;
            try testing.expect(@abs(off.x) < slip and @abs(off.z) < 0.002);
        }
    };
}

test "a turning door sweeps along what it reaches, and lets nothing through" {
    var builder: Builder = .{};
    defer builder.deinit();
    // Hinged at the origin, 3 cm thick.
    try builder.box(v(0, 0, -0.015), v(1.2, 2, 0.015));
    var door = try builder.grid();
    defer door.deinit(testing.allocator);
    const grids = [_]Grid{ .of(&.{}), .of(&door) };
    var prng: std.Random.DefaultPrng = .init(6);
    const random = prng.random();
    for ([_]u32{ 10, 60, 1000 }) |rate| {
        const seconds = 1 / @as(f32, @floatFromInt(rate));
        var states: [300]State = undefined;
        // Within the quarter it turns through, ahead of it.
        for (&states) |*state| {
            const angle = 0.2 + random.float(f32) * 1.2;
            const distance = 0.1 + random.float(f32);
            state.* = particle(v(distance * @cos(angle), 0.2 + random.float(f32) * 1.6, distance * @sin(angle)), .zero);
        }
        var shape: Shape = .{ .form = Shape.second_grid };
        var before: Pose = .{};
        const turn = std.math.pi / 2.0;
        for (1..rate + 1) |i| {
            const now: Pose = .{ .rotation = .fromAxisAngle(v(0, 1, 0), -turn * @as(f32, @floatFromInt(i)) * seconds) };
            shape.move(before, now);
            step(&states, .{ .gravity = 0, .bounce = 0, .friction = 0 }, .{ .grids = &grids, .shapes = (&shape)[0..1], .shape_count = 1, .seconds = seconds }, seconds, 1);
            before = now;
        }
        for (states) |state| {
            const at = before.unapply(vec(state.position));
            // Off the end, or still ahead of the door's face.
            try testing.expect(at.x > 1.199 or at.z >= 0.015);
        }
    }
}

test "what moves pushes particles no farther than the map lets it" {
    var walls: Builder = .{};
    defer walls.deinit();
    try walls.box(v(2, -30, -30), v(2.03, 30, 30));
    var map = try walls.grid();
    defer map.deinit(testing.allocator);
    const grids = [_]Grid{.of(&map)};
    for ([_]u32{ 10, 60, 1000 }) |rate| for ([_]u32{ Shape.box, Shape.sphere }) |form| {
        const seconds = 1 / @as(f32, @floatFromInt(rate));
        var states: [200]State = undefined;
        var prng: std.Random.DefaultPrng = .init(rate);
        for (&states) |*state| state.* = particle(randomPoint(prng.random(), v(0.5, -0.3, -0.3), v(1.9, 0.3, 0.3)), .zero);
        var shape: Shape = .{ .form = form, .half_size = v(0.4, 0.9, 0.4) };
        for (0..rate) |i| {
            const x = 5 * @as(f32, @floatFromInt(i)) * seconds;
            // Its front is at the wall after 0.3 s, and then goes on through.
            if (form == Shape.box and i * 10 == 3 * rate) for (states) |state| try testing.expect(state.position[0] > 1.9);
            shape.move(.{ .position = v(x, 0, 0) }, .{ .position = v(x + 5 * seconds, 0, 0) });
            step(&states, .{ .gravity = 0, .bounce = 0, .friction = 0 }, .{ .grids = &grids, .shapes = (&shape)[0..1], .shape_count = 1, .seconds = seconds }, seconds, 1);
            for (states) |state| try testing.expect(state.position[0] <= 2);
        }
    };
}

test "a particle inside a player or a body comes out at its nearest side" {
    const grids = [_]Grid{.of(&.{})};
    var shape: Shape = .{ .form = Shape.box, .half_size = v(0.4, 0.9, 0.4), .position = v(3, 1, 0), .position_before = v(3, 1, 0) };
    var states = [_]State{particle(v(3.3, 1.2, 0.1), .zero)};
    const world: World = .{ .grids = &grids, .shapes = (&shape)[0..1], .shape_count = 1, .seconds = 0.01 };
    step(&states, .{ .gravity = 0 }, world, 0.01, 1);
    try testing.expectApproxEqAbs(3.401, states[0].position[0], 1e-5);
    shape = .{ .form = Shape.sphere, .half_size = v(0.5, 0, 0), .position = v(3, 1, 0), .position_before = v(3, 1, 0) };
    states = .{particle(v(3, 0.8, 0), .zero)};
    step(&states, .{ .gravity = 0 }, world, 0.01, 1);
    try testing.expectApproxEqAbs(0.499, states[0].position[1], 1e-5);
}

test "a particle born during a frame meets what moves where it then is" {
    const grids = [_]Grid{.of(&.{})};
    // Passes over the particle's place in the first half of the frame.
    var shape: Shape = .{ .form = Shape.sphere, .half_size = v(0.2, 0, 0), .position_before = v(-1, 0, 0), .position = v(1, 0, 0) };
    const world: World = .{ .grids = &grids, .shapes = (&shape)[0..1], .shape_count = 1, .seconds = 0.1 };
    var states = [_]State{particle(v(-0.5, 0, 0), .zero)};
    step(&states, .{ .gravity = 0 }, world, 0.04, 1);
    try testing.expectEqual(-0.5, states[0].position[0]);
    states = .{particle(v(-0.5, 0, 0), .zero)};
    step(&states, .{ .gravity = 0 }, world, 0.1, 1);
    try testing.expect(states[0].position[0] > 1.19);
}
