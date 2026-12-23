//! The moving shapes particles collide with: where each is, and where it
//! was when a frame was last recorded, as particles move from then to now.
//! Knows nothing of the GPU.

const std = @import("std");
const core = @import("core");
const ParticleBursts = @import("ParticleBursts.zig");
const ParticleShape = @import("ParticleShape.zig");

const Aabb = core.math.Aabb;
const Pose = core.math.Pose;
const Quat = core.math.Quat;
const Vec3 = core.math.Vec3;
const log = core.log;

/// Allocates nothing.
pub const ParticleShapes = @This();

/// The most shapes at once.
pub const shapes_max = 128;
/// A shape faster than this was put elsewhere, as a player spawned anew
/// is, and pushes nothing on its way, m/s.
const speed_max = 100;
/// Added around a shape, m: more than the shader stops particles off it.
const slack = 0.01;

/// Must match `CollisionShape` in `shaders/particle_collision.slang`.
pub const GpuShape = extern struct {
    rotation_before: Quat,
    rotation: Quat,
    position_before: Vec3,
    /// 0 is a sphere, 1 a box, and above that its grid is one less.
    form: u32,
    position: Vec3,
    padding: f32 = 0,
    half_size: Vec3 = .zero,
    padding_2: f32 = 0,
    middle: Vec3,
    reach: f32,
};

const Motion = struct {
    before: Pose,
    /// How fast any of it moves, m/s.
    speed: f32,
};

now: [shapes_max]ParticleShape = undefined,
now_count: usize = 0,
/// As of the last frame recorded, at `recorded_clock`.
before: [shapes_max]ParticleShape = undefined,
before_count: usize = 0,
recorded_clock: f64 = 0,
/// Set once too many were given.
warned_full: bool = false,

/// Has `list` be all there is from now on, dropping (logged once) those past `shapes_max`.
pub fn set(shapes: *ParticleShapes, list: []const ParticleShape) void {
    if (list.len > shapes_max and !shapes.warned_full) {
        log.warn(.render, "particles collide with the first {d} of {d} moving shapes (logged once)", .{ shapes_max, list.len });
        shapes.warned_full = true;
    }
    shapes.now_count = @min(list.len, shapes_max);
    @memcpy(shapes.now[0..shapes.now_count], list[0..shapes.now_count]);
}

/// Notes that a frame was recorded with the shapes where they are, at `clock` of the bursts.
pub fn recorded(shapes: *ParticleShapes, clock: f64) void {
    @memcpy(shapes.before[0..shapes.now_count], shapes.now[0..shapes.now_count]);
    shapes.before_count = shapes.now_count;
    shapes.recorded_clock = clock;
}

/// How long the shapes took from where they were, at `clock` of the bursts.
pub fn secondsSinceRecorded(shapes: *const ParticleShapes, clock: f64) f32 {
    return @floatCast(clock - shapes.recorded_clock);
}

/// Writes the shapes that particles of `bursts` may meet in the next frame
/// recorded into `out`, and returns those used. Tells the bursts how fast
/// what they may meet is. `reaches` is how far the corners of each moving
/// mesh are from its origin, m; a shape of a mesh not there is left out.
pub fn gather(shapes: *const ParticleShapes, bursts: *ParticleBursts, reaches: []const f32, out: *[shapes_max]GpuShape) []GpuShape {
    const seconds = shapes.secondsSinceRecorded(bursts.clock);
    var count: usize = 0;
    for (shapes.now[0..shapes.now_count]) |shape| {
        const size = switch (shape.form) {
            .sphere => |radius| radius,
            .box => |half_size| half_size.length(),
            .mesh => |mesh| if (mesh < reaches.len) reaches[mesh] else continue,
        };
        const motion = shapes.motionOf(shape, size, seconds);
        const middle = motion.before.position.add(shape.pose.position).scale(0.5);
        const reach = size + slack + shape.pose.position.sub(middle).length();
        if (!bursts.meet(middle, reach, motion.speed)) continue;
        out[count] = gpuShape(shape, motion.before, middle, reach);
        count += 1;
    }
    return out[0..count];
}

fn motionOf(shapes: *const ParticleShapes, shape: ParticleShape, size: f32, seconds: f32) Motion {
    const still: Motion = .{ .before = shape.pose, .speed = 0 };
    if (seconds <= 0) return still;
    const before = for (shapes.before[0..shapes.before_count]) |*before| {
        if (before.id == shape.id) break before.pose;
    } else return still;
    const turn = before.rotation.conjugate().mul(shape.pose.rotation);
    // Not from `w`, whose rounding would turn what stands still.
    const angle = 2 * std.math.asin(@min((Vec3{ .x = turn.x, .y = turn.y, .z = turn.z }).length(), 1));
    const speed = (shape.pose.position.sub(before.position).length() + angle * size) / seconds;
    return if (speed <= speed_max) .{ .before = before, .speed = speed } else still;
}

fn gpuShape(shape: ParticleShape, before: Pose, middle: Vec3, reach: f32) GpuShape {
    const a = before.rotation;
    const b = shape.pose.rotation;
    // Either sign turns alike, but only alike signs blend the short way.
    const sign: f32 = if (a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w < 0) -1 else 1;
    return .{
        .rotation_before = .{ .x = a.x * sign, .y = a.y * sign, .z = a.z * sign, .w = a.w * sign },
        .rotation = b,
        .position_before = before.position,
        .form = switch (shape.form) {
            .sphere => 0,
            .box => 1,
            .mesh => |mesh| 2 + mesh,
        },
        .position = shape.pose.position,
        .half_size = switch (shape.form) {
            .sphere => |radius| .{ .x = radius, .y = radius, .z = radius },
            .box => |half_size| half_size,
            .mesh => .zero,
        },
        .middle = middle,
        .reach = reach,
    };
}

comptime {
    std.debug.assert(@sizeOf(GpuShape) == 96 and @offsetOf(GpuShape, "form") == 44 and @offsetOf(GpuShape, "reach") == 92);
}

const testing = std.testing;

fn testBursts(origin: Vec3) !ParticleBursts {
    var bursts: ParticleBursts = .init(testing.allocator);
    errdefer bursts.deinit();
    try bursts.play(.{
        .emitter = .{
            .count = 1,
            .texture = null,
            .blend = .alpha,
            .lifetime_seconds = .exactly(9),
            .speed = .exactly(1),
            .size_start = .exactly(0.1),
            .size_end = .exactly(0.1),
            .color_start = @splat(1),
            .color_end = @splat(1),
            .collision = .{},
        },
        .origin = origin,
        .seed = 0,
    }, 0);
    return bursts;
}

fn ball(id: u32, x: f32) ParticleShape {
    return .{ .id = id, .form = .{ .sphere = 0.5 }, .pose = .{ .position = .{ .x = x, .y = 0, .z = 0 } } };
}

test "a shape moves from where it was recorded, over frames that were not, and a new one stands still" {
    var bursts = try testBursts(.zero);
    defer bursts.deinit();
    var shapes: ParticleShapes = .{};
    var out: [shapes_max]GpuShape = undefined;
    shapes.set(&.{ball(7, 0.5)});
    shapes.recorded(bursts.clock);
    for ([_]f32{ 0.6, 0.7 }) |x| {
        bursts.step(0.1);
        shapes.set(&.{ ball(3, 0), ball(7, x) });
    }
    const near = shapes.gather(&bursts, &.{}, &out);
    try testing.expectEqual(2, near.len);
    try testing.expectEqual(0, near[0].position_before.x);
    try testing.expectEqual(0.5, near[1].position_before.x);
    try testing.expectApproxEqAbs(0.7, near[1].position.x, 1e-6);
    try testing.expectApproxEqAbs(0.2, shapes.secondsSinceRecorded(bursts.clock), 1e-6);
    // The ball holding both places.
    try testing.expectApproxEqAbs(0.6, near[1].middle.x, 1e-6);
    try testing.expect(near[1].reach >= 0.6);
}

test "a shape put elsewhere at once does not sweep there" {
    var bursts = try testBursts(.zero);
    defer bursts.deinit();
    var shapes: ParticleShapes = .{};
    var out: [shapes_max]GpuShape = undefined;
    shapes.set(&.{ball(1, 30)});
    shapes.recorded(bursts.clock);
    bursts.step(0.01);
    shapes.set(&.{ball(1, 0)});
    try testing.expectEqual(0, shapes.gather(&bursts, &.{}, &out)[0].position_before.x);
}

test "shapes out of every colliding burst's reach, or of a mesh not there, are left out" {
    var bursts = try testBursts(.{ .x = 10, .y = 0, .z = 0 });
    defer bursts.deinit();
    var shapes: ParticleShapes = .{};
    var out: [shapes_max]GpuShape = undefined;
    const door: ParticleShape = .{ .id = 2, .form = .{ .mesh = 1 }, .pose = .{ .position = .{ .x = 8, .y = 0, .z = 0 } } };
    shapes.set(&.{ ball(1, 0), door });
    try testing.expectEqual(0, shapes.gather(&bursts, &.{3}, &out).len);
    const near = shapes.gather(&bursts, &.{ 3, 3 }, &out);
    try testing.expectEqual(1, near.len);
    try testing.expectEqual(3, near[0].form);
    bursts.pending.items[0].burst.emitter.collision = null;
    try testing.expectEqual(0, shapes.gather(&bursts, &.{ 3, 3 }, &out).len);
}

test "rotations blend the short way" {
    const turned: Quat = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, 0.1);
    const same: Quat = .{ .x = -turned.x, .y = -turned.y, .z = -turned.z, .w = -turned.w };
    const shape: ParticleShape = .{ .id = 0, .form = .{ .sphere = 1 }, .pose = .{ .rotation = same } };
    const gpu = gpuShape(shape, .{}, .zero, 1);
    try testing.expect(gpu.rotation_before.w * gpu.rotation.w > 0);
}
