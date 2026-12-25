//! Checks `shaders/particle_weather.slang`, compiled to C++: that weather
//! is as thick wherever its middle goes, stays out of what is roofed over,
//! and lies still where it lands.

const std = @import("std");
const core = @import("core");
const check = @import("particle_check.zig");
const collision = @import("collision_check.zig");

const testing = std.testing;
const Kind = collision.Kind;
const State = check.State;
const Vec3 = core.math.Vec3;
const World = collision.World;
const run = check.particle_check_run;
const v = collision.v;
const vec = collision.vec;

const weather_on = 1;
const weather_ending = 2;
const weather_gone = 3;
const resting = 1 << 31;
const hidden = 1 << 30;

/// Falls at 1 m/s and lands dead.
const snow: Kind = .{ .gravity = 4, .drag = 4, .bounce = 0, .friction = 20, .weather = weather_on, .reach = 10 };

/// The farthest swinging takes one of `start` from its line, m.
const swing_reach = 2 * 0.35 / 0.8 + 0.01;

const nowhere: World = .{ .grids = &.{collision.Grid.of(&.{})} };

fn start(states: []State, kind: Kind, world: World) void {
    for (states, 0..) |*state, i| {
        state.* = collision.particle(.zero, .zero);
        state.lifetime = 6 + 4 * @as(f32, @floatFromInt(i % 97)) / 97;
        state.rotation = @floatFromInt(i % 7);
        state.spin = if (i % 2 == 0) 1.2 else -0.8;
    }
    run(.weather_start, @intCast(states.len), &.{ .particles = states.ptr, .kinds = &kind, .world = &world, .numbers = .{ 5, 0 } });
}

fn step(states: []State, kind: Kind, world: World, seconds: f32, steps: u32) void {
    run(.weather, @intCast(states.len), &.{ .particles = states.ptr, .kinds = &kind, .world = &world, .numbers = .{ steps, 0 }, .motion = .{ 0, 0, seconds } });
}

fn share(state: State, kind: Kind, eye: Vec3) f32 {
    var one = state;
    var result: f32 = 0;
    run(.weather_share, 1, &.{ .particles = (&one)[0..1], .depths = (&result)[0..1], .kinds = &kind, .motion = .{ eye.x, eye.y, eye.z } });
    return result;
}

/// Whether as many as belong there are in each eighth of the box, give or take a fifth.
fn expectEven(states: []const State, center: Vec3) !void {
    var counts: [8]f32 = @splat(0);
    for (states) |state| {
        const off = vec(state.position).sub(center);
        try testing.expect(@abs(off.x) <= 10.001 and @abs(off.z) <= 10.001 and off.y >= -4.001 and off.y <= 6.001);
        counts[@as(usize, @intFromBool(off.x > 0)) + 2 * @as(usize, @intFromBool(off.z > 0)) + 4 * @as(usize, @intFromBool(off.y > 1))] += 1;
    }
    const expected = @as(f32, @floatFromInt(states.len)) / 8;
    for (counts) |count| try testing.expectApproxEqAbs(expected, count, expected / 5);
}

test "weather is as thick from the start, however fast its middle moves, and after a jump" {
    var states: [4000]State = undefined;
    var kind = snow;
    kind.wind = v(3, 0, -1);
    kind.center = v(500, 20, -300);
    start(&states, kind, nowhere);
    try expectEven(&states, kind.center);
    for ([_]f32{ 1, 1.0 / 60.0, 0.001 }) |seconds| for ([_]Vec3{ .zero, v(7, 0, 0), v(-40, 15, 60) }) |velocity| {
        for (0..200) |_| {
            kind.center = kind.center.add(velocity.scale(seconds));
            step(&states, kind, nowhere, seconds, 1);
        }
        try expectEven(&states, kind.center);
        kind.center = kind.center.add(v(137, -40, 9));
        step(&states, kind, nowhere, seconds, 1);
        try expectEven(&states, kind.center);
    };
}

test "a moving middle leaves particles where they are in the world, and one that comes back finds them there" {
    var states: [500]State = undefined;
    var kind = snow;
    kind.gravity = 0;
    start(&states, kind, nowhere);
    for (&states) |*state| state.spin = 0;
    const before = states;
    kind.center = v(4, 0, 3);
    step(&states, kind, nowhere, 1e-6, 1);
    var moved: usize = 0;
    for (states, before) |now, was| {
        const off = vec(now.position).sub(vec(was.position));
        // By whole boxes or not at all.
        for ([_]f32{ off.x, off.y, off.z }, [_]f32{ 20, 10, 20 }) |distance, size| {
            const boxes = distance / size;
            try testing.expectApproxEqAbs(@round(boxes), boxes, 1e-4);
        }
        if (off.length() > 1) moved += 1;
    }
    try testing.expect(moved > 50 and moved < 250);
    kind.center = .zero;
    step(&states, kind, nowhere, 1e-6, 1);
    for (states, before) |now, was| try testing.expect(vec(now.position).sub(vec(was.position)).length() < 1e-3);
}

test "nothing shows in a shed but what the wind blows in at its open sides" {
    var builder: collision.Builder = .{};
    defer builder.deinit();
    // Walls at -x and -z, open at +x and +z; roof at 3 m, 6 by 6 m.
    try collision.shed(&builder);
    var grid = try builder.grid();
    defer grid.deinit(testing.allocator);
    const world: World = .{ .grids = &.{collision.Grid.of(&grid)} };
    var states: [6000]State = undefined;
    for ([_]Vec3{ .zero, v(3, 0, 1), v(-0.5, 0, 0), v(-2, 0, 0), v(-1, 0, -4), v(-30, 0, 0) }) |wind| {
        var kind = snow;
        kind.wind = wind;
        kind.center = v(1, 1.6, 0);
        start(&states, kind, world);
        // How far in the wind brings what falls past the roof's edge.
        const deep_x = 3 - @max(0, -wind.x) * 3 - swing_reach;
        const deep_z = 3 - @max(0, -wind.z) * 3 - swing_reach;
        var seen: usize = 0;
        for (0..60) |i| {
            if (i % 20 == 19) kind.center.x -= 1.5;
            step(&states, kind, world, 0.05, 4);
            for (states) |state| {
                if (state.kind & hidden != 0) continue;
                const at = vec(state.position);
                seen += 1;
                // Nor in the floor.
                if (@max(@abs(at.x), @abs(at.z)) < 5.9) try testing.expect(at.y >= -0.001 or at.y < -1);
                if (at.y > 0 and at.y < 2.99 and at.x > -2.96 and at.z > -2.96) try testing.expect(at.x >= deep_x or at.z >= deep_z);
            }
        }
        try testing.expect(seen > 60 * states.len / 4);
    }
}

test "no weather gets into a room hollowed out of solid, whose ceiling has no top" {
    var builder: collision.Builder = .{};
    defer builder.deinit();
    try builder.room(v(1, 0, -9), v(9, 7, 9), .open);
    try builder.room(v(-9, 0, -9), v(0, 3, 9), .ceiling);
    var grid = try builder.grid();
    defer grid.deinit(testing.allocator);
    const world: World = .{ .grids = &.{collision.Grid.of(&grid)} };
    var states: [6000]State = undefined;
    for ([_]Vec3{ .zero, v(0.8, 0, 0.3), v(-0.6, 0, 0.2) }) |wind| {
        var kind = snow;
        kind.wind = wind;
        kind.center = v(0, 1.6, 0);
        start(&states, kind, world);
        var outdoors: usize = 0;
        for (0..60) |_| {
            step(&states, kind, world, 0.05, 4);
            for (states) |state| {
                if (state.kind & hidden != 0) continue;
                const at = vec(state.position);
                if (at.y < 0 or at.y > 3) continue;
                if (at.x > 1 and at.x < 9) outdoors += 1;
                try testing.expect(at.x <= -9 or at.x >= 0 or @abs(at.z) >= 9);
            }
        }
        try testing.expect(outdoors > 60 * states.len / 20);
    }
}

test "no weather is born under a lift, which is not in the map" {
    var builder: collision.Builder = .{};
    defer builder.deinit();
    try builder.box(v(-20, -1, -20), v(20, 0, 20));
    var floor = try builder.grid();
    defer floor.deinit(testing.allocator);
    var cabin: collision.Builder = .{};
    defer cabin.deinit();
    try cabin.box(v(-4, 0, -4), v(4, 0.2, 4));
    var roof = try cabin.grid();
    defer roof.deinit(testing.allocator);
    // Under the top of what the map's grid spans.
    var post: collision.Builder = .{};
    defer post.deinit();
    try post.box(v(-20, -1, -20), v(20, 0, 20));
    try post.box(v(15, 0, 15), v(16, 9, 16));
    var map = try post.grid();
    defer map.deinit(testing.allocator);
    const grids = [_]collision.Grid{ .of(&map), .of(&roof) };
    var shape: collision.Shape = .{ .form = collision.Shape.second_grid };
    shape.move(.{ .position = v(0, 3, 0) }, .{ .position = v(0, 3, 0) });
    const world: World = .{ .grids = &grids, .shapes = (&shape)[0..1], .shape_count = 1, .seconds = 0.05 };
    var states: [3000]State = undefined;
    start(&states, snow, world);
    for (0..100) |_| {
        step(&states, snow, world, 0.05, 1);
        for (states) |state| {
            if (state.kind & hidden != 0) continue;
            const at = vec(state.position);
            if (at.y < 2.9 and at.y > 0) try testing.expect(@max(@abs(at.x), @abs(at.z)) > 4 - swing_reach);
        }
    }
}

test "snow lies still where it lands, whatever the wind, and a door still sweeps it along" {
    var builder: collision.Builder = .{};
    defer builder.deinit();
    try builder.box(v(-20, -1, -20), v(20, 0, 20));
    var floor = try builder.grid();
    defer floor.deinit(testing.allocator);
    const grids = [_]collision.Grid{.of(&floor)};
    const world: World = .{ .grids = &grids };
    var kind = snow;
    kind.wind = v(4, 0, 0);
    for ([_]u32{ 20, 144, 1000 }) |rate| {
        var states: [200]State = undefined;
        for (&states, 0..) |*state, i| {
            state.* = collision.particle(v(@as(f32, @floatFromInt(i)) * 0.01, 0.3, 0), v(4, -1, 0));
            state.spin = 2;
        }
        const seconds = 1 / @as(f32, @floatFromInt(rate));
        step(&states, kind, world, seconds, rate);
        const landed = states;
        step(&states, kind, world, seconds, rate);
        for (states, landed) |now, was| {
            try testing.expect(was.kind & resting != 0 and now.kind & resting != 0);
            try testing.expectEqual(was.position, now.position);
            try testing.expectEqual(was.rotation, now.rotation);
            try testing.expect(now.age > was.age);
        }
        // Low and wide, moving at 1 m/s along z.
        var shape: collision.Shape = .{ .form = collision.Shape.box, .half_size = v(8, 0.5, 0.1) };
        for (0..rate) |i| {
            const z = -0.5 + @as(f32, @floatFromInt(i)) * seconds;
            shape.move(.{ .position = v(0, 0.51, z) }, .{ .position = v(0, 0.51, z + seconds) });
            step(&states, kind, .{ .grids = &grids, .shapes = (&shape)[0..1], .shape_count = 1, .seconds = seconds }, seconds, 1);
        }
        // What is as low as the gap under it stays.
        for (states) |state| try testing.expect(state.position[2] >= 0 and state.position[1] < 1.1);
    }
}

test "snow lies still on a lift going up and down, and turns again once born again" {
    var kind = snow;
    kind.wind = v(1, 0, 0);
    for ([_]u32{ 20, 144, 1000 }) |rate| {
        const seconds = 1 / @as(f32, @floatFromInt(rate));
        var states: [50]State = undefined;
        for (&states, 0..) |*state, i| {
            state.* = collision.particle(v(@as(f32, @floatFromInt(i)) * 0.01, 0.4, 0), v(1, -1, 0));
            state.lifetime = 4;
            state.spin = 2;
        }
        var shape: collision.Shape = .{ .form = collision.Shape.box, .half_size = v(5, 0.1, 5) };
        var height: f32 = 0;
        var landed: [states.len]State = undefined;
        // Up 1 m/s for two seconds, then down slower than they fall.
        for (0..3 * rate) |i| {
            if (i == rate) landed = states;
            const next = height + if (i < 2 * rate) seconds else -0.3 * seconds;
            shape.move(.{ .position = v(0, height, 0) }, .{ .position = v(0, next, 0) });
            height = next;
            step(&states, kind, .{ .grids = nowhere.grids, .shapes = (&shape)[0..1], .shape_count = 1, .seconds = seconds }, seconds, 1);
        }
        for (states, landed) |now, was| {
            try testing.expectApproxEqAbs(height + 0.1, now.position[1], 0.02);
            try testing.expectEqual(was.rotation, now.rotation);
        }
        step(&states, kind, nowhere, seconds, rate + rate / 2);
        for (states, landed) |now, was| try testing.expect(now.rotation != was.rotation);
    }
}

test "snow with a time to lie fades from what is seen of it to nothing in that time, and none pops" {
    var builder: collision.Builder = .{};
    defer builder.deinit();
    try builder.box(v(-20, -1, -20), v(20, 0, 20));
    var floor = try builder.grid();
    defer floor.deinit(testing.allocator);
    const world: World = .{ .grids = &.{.of(&floor)} };
    var kind = snow;
    kind.landed_seconds = 0.5;
    const far = v(-3, 1, 0);
    for ([_]u32{ 20, 144, 1000 }) |rate| {
        const seconds = 1 / @as(f32, @floatFromInt(rate));
        // Just born, half faded in, in full, and already fading out.
        for ([_]f32{ 0.02, 0.4, 4, 7 }) |age| {
            var state = collision.particle(v(1, 0.02, 1), v(0, -1, 0));
            state.lifetime = 8;
            state.age = age;
            var before = share(state, kind, far);
            var lying: f32 = 0;
            // One that dies is born again elsewhere, at once.
            while (state.age >= age) : (lying += seconds) {
                step((&state)[0..1], kind, world, seconds, 1);
                if (state.kind & resting == 0 and lying > 0.1) break;
                const now = share(state, kind, far);
                // At most a smoothstep's steepest, 1.5 of all in the time to lie, and a frame's falling.
                if (now > 0) try testing.expectApproxEqAbs(before, now, 1.6 * seconds / kind.landed_seconds + 0.03);
                before = now;
            }
            try testing.expect(before < 1.6 * seconds / kind.landed_seconds + 0.03);
            try testing.expect(lying <= kind.landed_seconds + 0.05 + 2 * seconds);
        }
    }
}

test "weather that stops thins out till none is left after a second and a half, and is gone at once when told so" {
    var states: [500]State = undefined;
    var kind = snow;
    start(&states, kind, nowhere);
    step(&states, kind, nowhere, 1, 30);
    for (states) |state| try testing.expect(state.age < state.lifetime);
    kind.weather = weather_ending;
    // About a third each half second, whatever the frame rate.
    for ([_]f32{ 330, 170 }) |left| {
        step(&states, kind, nowhere, 0.01, 50);
        var alive: f32 = 0;
        for (states) |state| alive += @floatFromInt(@intFromBool(state.age < state.lifetime));
        try testing.expect(alive > left - 70 and alive < left + 30);
    }
    step(&states, kind, nowhere, 0.5, 1);
    for (states) |state| try testing.expect(state.age >= state.lifetime);
    start(&states, snow, nowhere);
    kind.weather = weather_gone;
    step(&states, kind, nowhere, 0.001, 1);
    for (states) |state| try testing.expect(state.age >= state.lifetime);
}

test "weather has faded away wherever it comes in, begins, or ends, and before the eye" {
    const middle: State = blk: {
        var state = collision.particle(v(1, 1, 2), .zero);
        state.lifetime = 8;
        state.age = 4;
        break :blk state;
    };
    const far = v(-3, 1, 0);
    try testing.expectEqual(1, share(middle, snow, far));
    for ([_]Vec3{ v(9.999, 1, 0), v(0, 1, -9.999), v(7.2, 1, 7.2), v(0, 5.999, 0), v(0, -3.999, 0) }) |edge| {
        var state = middle;
        state.position = .{ edge.x, edge.y, edge.z };
        try testing.expect(share(state, snow, far) < 1e-3);
    }
    for ([_]f32{ 0, 7.999 }) |age| {
        var state = middle;
        state.age = age;
        try testing.expect(share(state, snow, far) < 1e-3);
    }
    try testing.expectEqual(0, share(middle, snow, v(1, 1.2, 2)));
}
