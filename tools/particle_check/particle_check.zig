//! Checks `shaders/particle_model.slang`, compiled to C++: how particles are
//! born, move, die, and are ordered. How they collide is in `collision_check.zig`, and
//! weather in `weather_check.zig`.

const std = @import("std");
const testing = std.testing;
const collision_check = @import("collision_check.zig");
const weather_check = @import("weather_check.zig");

/// Must match `ParticleState` in `shaders/particle_model.slang`.
pub const State = extern struct {
    position: [3]f32,
    age: f32,
    velocity: [3]f32,
    lifetime: f32,
    rotation: f32,
    spin: f32,
    sizes: u32,
    kind: u32,
};

/// Must match `ParticleBurst` in `shaders/particle_model.slang`.
const Burst = extern struct {
    origin: [3]f32 = @splat(0),
    first: u32 = 0,
    count: u32 = 0,
    kind: u32 = 0,
    seed: u32 = 0,
    seconds: f32 = 0,
    lifetime: [2]f32 = .{ 1, 1 },
    speed: [2]f32 = .{ 0, 0 },
    start_radius: [2]f32 = .{ 0, 0 },
    size_start: [2]f32 = .{ 1, 1 },
    size_end: [2]f32 = .{ 1, 1 },
    spin: [2]f32 = .{ 0, 0 },
    padding: [4]f32 = @splat(0),
};

/// Must match `ParticleCounters` in `shaders/particle_model.slang`.
const Counters = extern struct {
    alive: u32 = 0,
    survivors: u32 = 0,
    dead: u32 = 0,
    accepted: u32 = 0,
    alive_base: u32 = 0,
    dead_base: u32 = 0,
    dropped: u32 = 0,
    visible: u32 = 0,
    misordered: u32 = 0,
    padding: [3]u32 = @splat(0),
};

/// Must match `ParticleCrossing` in `shaders/particle_model.slang`.
const Crossing = extern struct {
    low: [2]f32,
    high: [2]f32,
    near: f32,
    far: f32,
    padding: [2]u32 = @splat(0),
};

/// In the order of `entries` in runner.cpp.
pub const Check = enum(u32) { step, born, size, burst, plan, key, gap, crossing, trace, collide, weather_start, weather, weather_share };

/// Must match `Inputs` in runner.cpp; an entry point reads and writes only some.
pub const Inputs = extern struct {
    particles: ?[*]State = null,
    bursts: ?[*]const Burst = null,
    counters: ?[*]Counters = null,
    depths: ?[*]f32 = null,
    results: ?[*]u32 = null,
    boundaries: ?[*]const f32 = null,
    crossings: ?[*]const Crossing = null,
    kinds: ?*const collision_check.Kind = null,
    world: ?*const collision_check.World = null,
    numbers: [2]u32 = @splat(0),
    motion: [3]f32 = @splat(0),
};

pub extern fn particle_check_run(check: Check, count: u32, inputs: *const Inputs) void;

test {
    _ = collision_check;
    _ = weather_check;
}

fn length(v: [3]f32) f32 {
    return @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
}

fn isWithin(range: [2]f32, value: f32) bool {
    const slack = 1e-4;
    return value >= range[0] - slack and value <= range[1] + slack;
}

/// `velocity` after `seconds` of gravity and drag, added up in a thousand small steps.
fn slowed(velocity: [3]f32, gravity: f32, drag: f32, seconds: f32) [3]f32 {
    var result: [3]f32 = undefined;
    const dt = @as(f64, seconds) / 1000;
    for (&result, velocity, [_]f64{ 0, -gravity, 0 }) |*out, start, pull| {
        var v: f64 = start;
        for (0..1000) |_| {
            const halfway = v + (pull - drag * v) * dt / 2;
            v += (pull - drag * halfway) * dt;
        }
        out.* = @floatCast(v);
    }
    return result;
}

/// How a particle is to move; true when it died.
fn expectedStep(state: *State, gravity: f32, drag: f32, seconds: f32) bool {
    state.age += seconds;
    state.velocity = slowed(state.velocity, gravity, drag, seconds);
    for (&state.position, state.velocity) |*p, v| p.* += v * seconds;
    state.rotation += state.spin * seconds;
    return state.age >= state.lifetime;
}

test "a step ages, pulls down and slows, then moves as fast as that leaves it" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..2000) |_| {
        var expected: State = .{
            .position = .{ random.float(f32) * 20 - 10, random.float(f32) * 20 - 10, random.float(f32) * 20 - 10 },
            .age = random.float(f32),
            .velocity = .{ random.float(f32) * 20 - 10, random.float(f32) * 20 - 10, random.float(f32) * 20 - 10 },
            .lifetime = 0.5 + random.float(f32),
            .rotation = random.float(f32) * 6,
            .spin = random.float(f32) * 6 - 3,
            .sizes = 0,
            .kind = 0,
        };
        var stepped = expected;
        const motion: [3]f32 = .{ random.float(f32) * 30 - 10, random.float(f32) * 8, random.float(f32) * 0.2 };
        var died: u32 = 0;
        particle_check_run(.step, 1, &.{ .particles = (&stepped)[0..1], .results = (&died)[0..1], .motion = motion });
        const expected_death = expectedStep(&expected, motion[0], motion[1], motion[2]);
        try testing.expectEqual(expected_death, died == 1);
        for (expected.position, stepped.position) |a, b| try testing.expectApproxEqAbs(a, b, 1e-4);
        for (expected.velocity, stepped.velocity) |a, b| try testing.expectApproxEqAbs(a, b, 1e-4);
        try testing.expectApproxEqAbs(expected.rotation, stepped.rotation, 1e-4);
    }
}

test "what falls through air gets as fast at any frame rate" {
    // As the snow module's flakes, a light smoke, and drag too weak to notice.
    for ([_][2]f32{ .{ 4, 4 }, .{ -0.5, 1.5 }, .{ 9.8, 1e-4 } }) |motion| {
        const gravity, const drag = motion;
        const expected = -gravity / drag * -std.math.expm1(-@as(f64, drag) * 2);
        for ([_]u32{ 10, 30, 60, 1000 }) |rate| {
            var state: State = .{ .position = @splat(0), .age = 0, .velocity = @splat(0), .lifetime = 10, .rotation = 0, .spin = 0, .sizes = 0, .kind = 0 };
            var died: u32 = 0;
            for (0..2 * rate) |_| particle_check_run(.step, 1, &.{ .particles = (&state)[0..1], .results = (&died)[0..1], .motion = .{ gravity, drag, 1 / @as(f32, @floatFromInt(rate)) } });
            try testing.expectApproxEqRel(expected, state.velocity[1], 1e-3);
        }
    }
}

test "a particle dies exactly at its lifetime" {
    var state: State = .{ .position = @splat(0), .age = 0.25, .velocity = @splat(0), .lifetime = 0.5, .rotation = 0, .spin = 0, .sizes = 0, .kind = 0 };
    var died: u32 = 0;
    particle_check_run(.step, 1, &.{ .particles = (&state)[0..1], .results = (&died)[0..1], .motion = .{ 0, 0, 0.125 } });
    try testing.expectEqual(0, died);
    particle_check_run(.step, 1, &.{ .particles = (&state)[0..1], .results = (&died)[0..1], .motion = .{ 0, 0, 0.125 } });
    try testing.expectEqual(1, died);
}

const born_count = 20000;

fn born(gpa: std.mem.Allocator, burst: Burst) ![]State {
    const states = try gpa.alloc(State, born_count);
    var bursts = [_]Burst{burst};
    particle_check_run(.born, born_count, &.{ .particles = states.ptr, .bursts = &bursts });
    return states;
}

test "particles are born evenly every way, each value within its range" {
    const burst: Burst = .{
        .origin = .{ 1, 2, 3 },
        .kind = 7,
        .seed = 12345,
        .lifetime = .{ 0.5, 2 },
        .speed = .{ 1, 4 },
        .start_radius = .{ 0.25, 0.5 },
        .spin = .{ 1, 3 },
    };
    const states = try born(testing.allocator, burst);
    defer testing.allocator.free(states);
    var mean: [3]f64 = @splat(0);
    var mean_square: [3]f64 = @splat(0);
    var mean_speed: f64 = 0;
    var turning_left: f64 = 0;
    for (states) |state| {
        const from_origin: [3]f32 = .{ state.position[0] - 1, state.position[1] - 2, state.position[2] - 3 };
        const speed = length(state.velocity);
        try testing.expect(isWithin(burst.start_radius, length(from_origin)));
        try testing.expect(isWithin(burst.speed, speed));
        try testing.expect(isWithin(burst.lifetime, state.lifetime));
        try testing.expect(isWithin(burst.spin, @abs(state.spin)));
        try testing.expect(isWithin(.{ 0, std.math.tau }, state.rotation));
        try testing.expectEqual(0, state.age);
        try testing.expectEqual(7, state.kind);
        for (&mean, &mean_square, state.velocity) |*m, *s, v| {
            m.* += v / speed / born_count;
            s.* += v / speed * v / speed / born_count;
        }
        mean_speed += speed / born_count;
        if (state.spin < 0) turning_left += 1.0 / @as(f64, born_count);
    }
    // Four standard deviations or more.
    for (mean) |m| try testing.expectApproxEqAbs(0, m, 0.017);
    for (mean_square) |s| try testing.expectApproxEqAbs(1.0 / 3.0, s, 0.01);
    try testing.expectApproxEqAbs(2.5, mean_speed, 0.03);
    try testing.expectApproxEqAbs(0.5, turning_left, 0.015);
}

test "a negative speed moves particles toward the origin" {
    const states = try born(testing.allocator, .{ .seed = 3, .speed = .{ -2, -1 }, .start_radius = .{ 1, 1 } });
    defer testing.allocator.free(states);
    for (states) |state| {
        var along: f32 = 0;
        for (state.position, state.velocity) |p, v| along += p * v;
        try testing.expect(along < -0.99);
    }
}

test "seeds repeat particles, and other seeds and neighbours share none" {
    const a = try born(testing.allocator, .{ .seed = 8, .lifetime = .{ 0, 1 } });
    defer testing.allocator.free(a);
    const again = try born(testing.allocator, .{ .seed = 8, .lifetime = .{ 0, 1 } });
    defer testing.allocator.free(again);
    const other = try born(testing.allocator, .{ .seed = 9, .lifetime = .{ 0, 1 } });
    defer testing.allocator.free(other);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(again));
    for (a[1..], a[0 .. a.len - 1], other[1..]) |state, neighbour, elsewhere| {
        try testing.expect(state.lifetime != neighbour.lifetime or state.rotation != neighbour.rotation);
        try testing.expect(state.lifetime != elsewhere.lifetime or state.rotation != elsewhere.rotation);
    }
}

test "sizes survive packing and move from birth to death" {
    const states = try born(testing.allocator, .{ .seed = 5, .size_start = .{ 0.013, 0.013 }, .size_end = .{ 7.3, 7.3 }, .lifetime = .{ 2, 2 } });
    defer testing.allocator.free(states);
    var sizes: [3]f32 = undefined;
    for (states[0..3], [_]f32{ 0, 1, 2 }) |*state, age| state.age = age;
    particle_check_run(.size, 3, &.{ .particles = states.ptr, .depths = &sizes });
    for ([_]f32{ 0.013, (0.013 + 7.3) / 2.0, 7.3 }, sizes) |expected, size| try testing.expectApproxEqRel(expected, size, 5e-4);
}

test "a particle finds the burst it is of" {
    const counts = [_]u32{ 1, 5, 1, 64, 2 };
    var bursts: [counts.len]Burst = undefined;
    var total: u32 = 0;
    for (&bursts, counts) |*burst, count| {
        burst.* = .{ .first = total, .count = count };
        total += count;
    }
    var found: [128]u32 = undefined;
    particle_check_run(.burst, total, &.{ .bursts = &bursts, .results = &found, .numbers = .{ bursts.len, 0 } });
    for (found[0..total], 0..) |index, i| {
        try testing.expect(bursts[index].first <= i and i < bursts[index].first + bursts[index].count);
    }
}

fn planned(before: Counters, requested: u32, alive_max: u32) Counters {
    var counters = before;
    particle_check_run(.plan, 1, &.{ .counters = (&counters)[0..1], .numbers = .{ requested, alive_max } });
    return counters;
}

test "births fill the pool up to what is asked, free, and allowed" {
    const some = planned(.{ .survivors = 10, .dead = 90, .dropped = 3 }, 20, 100);
    try testing.expectEqual(Counters{ .alive = 30, .dead = 70, .accepted = 20, .alive_base = 10, .dead_base = 90, .dropped = 3 }, some);
    const too_many = planned(.{ .survivors = 90, .dead = 10 }, 25, 100);
    try testing.expectEqual(Counters{ .alive = 100, .accepted = 10, .alive_base = 90, .dead_base = 10, .dropped = 15 }, too_many);
    const lowered = planned(.{ .survivors = 50, .dead = 50 }, 5, 20);
    try testing.expectEqual(Counters{ .alive = 50, .dead = 50, .alive_base = 50, .dead_base = 50, .dropped = 5 }, lowered);
    const nothing = planned(.{}, 0, 0);
    try testing.expectEqual(Counters{}, nothing);
}

fn keyOf(slot: u32, depth: f32) u32 {
    var depths = [_]f32{depth};
    var key: [1]u32 = undefined;
    particle_check_run(.key, 1, &.{ .depths = &depths, .results = &key, .numbers = .{ slot, 0 } });
    return key[0];
}

test "keys put slots first, then the far before the near" {
    var depth: f32 = 2000;
    while (depth > 0.05) : (depth *= 0.9995) {
        try testing.expect(keyOf(3, depth) < keyOf(3, depth * 0.9995));
    }
    try testing.expect(keyOf(3, 0.05) < keyOf(4, 2000));
    try testing.expect(keyOf(1022, 0) < keyOf(1023, 1e9));
    // Behind the camera and past the farthest depth told apart.
    try testing.expectEqual(keyOf(1, 0.01), keyOf(1, -5));
    try testing.expectEqual(1 << 20, keyOf(1, 1e9));
}

fn gapOf(boundaries: []const f32, depth: f32) u32 {
    var depths = [_]f32{depth};
    var gap: [1]u32 = undefined;
    particle_check_run(.gap, 1, &.{ .depths = &depths, .results = &gap, .boundaries = boundaries.ptr, .numbers = .{ @intCast(boundaries.len), 0 } });
    return gap[0];
}

test "a particle goes before every boundary nearer than it, and after those as near" {
    const boundaries = [_]f32{ 9, 5, 5, 2 };
    for ([_]f32{ 10, 9, 7, 5, 3, 2, 1 }, [_]u32{ 0, 1, 1, 3, 3, 4, 4 }) |depth, gap| {
        try testing.expectEqual(gap, gapOf(&boundaries, depth));
    }
    try testing.expectEqual(0, gapOf(&.{}, 4));
}

test "a particle crosses the group at its depth that it covers most of the screen with, the nearer of two alike" {
    const crossings = [_]Crossing{
        .{ .low = .{ -1e30, -1e30 }, .high = .{ 1e30, 1e30 }, .near = 5, .far = 9 },
        .{ .low = .{ 0, 0 }, .high = .{ 0.5, 0.5 }, .near = 4, .far = 6 },
    };
    // Position on screen and depth, then the group.
    const cases = [_]struct { [3]f32, u32 }{
        .{ .{ 0.25, 0.25, 5 }, 1 },
        .{ .{ 0.25, 0.25, 6 }, 1 },
        .{ .{ 0.25, 0.25, 6.01 }, 0 },
        .{ .{ 0.25, 0.25, 3.99 }, 2 },
        .{ .{ -0.09, 0.25, 5 }, 0 },
        .{ .{ -0.09, 0.25, 4.5 }, 1 },
        .{ .{ -0.11, 0.25, 4.5 }, 2 },
        .{ .{ 0.25, 0.61, 4.5 }, 2 },
    };
    for (cases) |case| {
        const at = case[0];
        var state: State = .{ .position = .{ at[0] * at[2], at[1] * at[2], at[2] }, .age = 0, .velocity = @splat(0), .lifetime = 1, .rotation = 0, .spin = 0, .sizes = 0, .kind = 0 };
        var found: u32 = undefined;
        const reach = 0.1 * at[2];
        particle_check_run(.crossing, 1, &.{ .particles = (&state)[0..1], .results = (&found)[0..1], .crossings = &crossings, .numbers = .{ crossings.len, 0 }, .motion = .{ reach, reach, 0 } });
        try testing.expectEqual(case[1], found);
    }
}
