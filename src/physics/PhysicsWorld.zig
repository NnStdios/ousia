//! A rigid-body world over Box3D: static, moving, and dynamic bodies,
//! stepped at a fixed rate.

const std = @import("std");
const b3 = @import("box3d");
const math = @import("core").math;
const Vec3 = math.Vec3;
const Quat = math.Quat;
const Pose = math.Pose;
const CollisionWorld = @import("CollisionWorld.zig");
const convert = @import("convert.zig");

/// Owns one Box3D world; free with `deinit`. Units are metres, kilograms,
/// and seconds, which Box3D is tuned for (moving shapes 0.1 to 10 m).
/// Y is up. At most 128 worlds may exist at once (Box3D's limit).
/// Not thread-safe.
pub const PhysicsWorld = @This();

/// Settings fixed for the world's lifetime.
pub const Config = struct {
    /// Downward acceleration along -Y in m/s^2.
    gravity: f32,
    /// Solver sub-steps per `step`; more is more accurate and slower. Nonzero.
    sub_steps: u8 = 4,
};

/// A body in this world. Plain data; valid until the body is removed or
/// the world is freed.
pub const BodyId = enum(u64) { _ };

/// A ball moved by gravity and collisions.
pub const Sphere = struct {
    /// m.
    center: Vec3,
    /// Unit length.
    rotation: Quat = .identity,
    /// m/s.
    velocity: Vec3 = .zero,
    /// How fast it turns about each axis of the world, radians/s.
    spin: Vec3 = .zero,
    /// m; above zero.
    radius: f32,
    /// kg; above zero.
    mass: f32,
    /// Share of its speed into a surface that it leaves with, 0 to 1.
    bounce: f32 = 0,
    /// Grip while sliding; 0 is ice, 1 is rubber.
    friction: f32 = 0.6,
    /// How quickly rolling dies out; 0 rolls on forever.
    rolling_resistance: f32 = 0,
};

/// Something solid without hollows, moved by gravity and collisions.
pub const Hull = struct {
    /// Where its origin is and how it is turned.
    pose: Pose,
    /// Its corners in its own space, m: its shape is their convex hull. Its origin may lie outside.
    points: []const Vec3,
    /// Of its middle, m/s.
    velocity: Vec3 = .zero,
    /// How fast it turns about each axis of the world, radians/s.
    spin: Vec3 = .zero,
    /// kg, spread evenly; above zero.
    mass: f32,
    /// As for a `Sphere`.
    bounce: f32 = 0,
    friction: f32 = 0.6,
};

/// Most corners a hull keeps; Box3D's own limit.
const hull_vertices_max = b3.max_hull_vertices;

id: b3.World,
sub_steps: u8,

/// An empty world.
pub fn init(config: Config) PhysicsWorld {
    std.debug.assert(config.sub_steps > 0);
    var def = b3.defaultWorldDef();
    def.gravity = .init(0, -config.gravity, 0);
    const id = b3.createWorld(&def);
    // Box3D only returns a null id past its world limit, which is a programming error.
    std.debug.assert(!id.isNull());
    return .{ .id = id, .sub_steps = config.sub_steps };
}

/// Frees the world and every body in it.
pub fn deinit(world: *PhysicsWorld) void {
    world.id.destroy();
}

/// Changes the downward acceleration along -Y, in m/s^2.
pub fn setGravity(world: *PhysicsWorld, gravity: f32) void {
    world.id.setGravity(.init(0, -gravity, 0));
}

/// Advances the simulation by `seconds`, which should be the same every call.
pub fn step(world: *PhysicsWorld, seconds: f32) void {
    world.id.step(seconds, world.sub_steps);
}

/// Adds an immovable box centred on `center`, `half_extents` metres from
/// the centre along each axis.
pub fn addStaticBox(world: *PhysicsWorld, center: Vec3, half_extents: Vec3) BodyId {
    var def = b3.defaultBodyDef();
    def.position = convert.toPos(center);
    const body = world.id.createBody(&def);
    const box = b3.makeBoxHull(half_extents.x, half_extents.y, half_extents.z);
    _ = body.createHullShape(&b3.defaultShapeDef(), box.hull());
    return fromBody(body);
}

/// Adds every static mesh `collision` holds now, one-sided as there. The
/// mesh data is shared, not copied, so `collision` must outlive this world.
pub fn addStaticMeshes(world: *PhysicsWorld, collision: *const CollisionWorld) void {
    if (collision.static_meshes.items.len == 0) return;
    const body = world.id.createBody(&b3.defaultBodyDef());
    for (collision.static_meshes.items) |mesh| _ = body.createMeshShape(&b3.defaultShapeDef(), mesh, .one);
}

/// Adds a body that goes where `moveBody` sends it and pushes dynamic
/// bodies out of its way, shaped as the convex hull of `points` in its own
/// space. Fails when the points span no volume.
pub fn addMovingHull(world: *PhysicsWorld, points: []const Vec3, pose: Pose) error{InvalidHull}!BodyId {
    const hull = try hullOf(points);
    defer hull.destroy();
    var def = b3.defaultBodyDef();
    def.type = .kinematic;
    def.position = convert.toPos(pose.position);
    def.rotation = convert.quatToB3(pose.rotation);
    const body = world.id.createBody(&def);
    _ = body.createHullShape(&b3.defaultShapeDef(), hull);
    return fromBody(body);
}

/// The convex hull of `points`; free it with its `destroy`.
fn hullOf(points: []const Vec3) error{InvalidHull}!*b3.HullData {
    if (points.len < 4 or points.len > std.math.maxInt(i32)) return error.InvalidHull;
    // Both vector types are three packed f32s; see the check below.
    return b3.createHull(@ptrCast(points), hull_vertices_max) orelse error.InvalidHull;
}

comptime {
    std.debug.assert(@sizeOf(Vec3) == @sizeOf(b3.Vec3));
}

/// Sends a moving hull towards `pose`, to arrive after the next `step` of
/// `seconds`. Call before every step: the body carries what it rests on and
/// knocks away what it meets at the speed this implies.
pub fn moveBody(world: *PhysicsWorld, id: BodyId, pose: Pose, seconds: f32) void {
    _ = world;
    const target: b3.WorldTransform = .{ .p = convert.toPos(pose.position), .q = convert.quatToB3(pose.rotation) };
    toBody(id).setTargetTransform(target, seconds, true);
}

/// Takes a body out of the simulation, or puts it back.
pub fn setBodyEnabled(world: *PhysicsWorld, id: BodyId, enabled: bool) void {
    _ = world;
    const body = toBody(id);
    if (body.isEnabled() == enabled) return;
    if (enabled) body.enable() else body.disable();
}

/// Adds a ball moved by gravity and collisions. It is checked along its
/// whole path each step, so a small fast one does not pass through a thin
/// moving hull.
pub fn addDynamicSphere(world: *PhysicsWorld, sphere: Sphere) BodyId {
    std.debug.assert(sphere.radius > 0 and sphere.mass > 0);
    var def = b3.defaultBodyDef();
    def.type = .dynamic;
    def.position = convert.toPos(sphere.center);
    def.rotation = convert.quatToB3(sphere.rotation);
    def.linearVelocity = convert.toB3(sphere.velocity);
    def.angularVelocity = convert.toB3(sphere.spin);
    def.isBullet = true;
    // A ball is the same from every side, so spinning fast cannot tunnel.
    def.allowFastRotation = true;
    const body = world.id.createBody(&def);
    var shape_def = b3.defaultShapeDef();
    const volume = 4.0 / 3.0 * std.math.pi * sphere.radius * sphere.radius * sphere.radius;
    shape_def.density = sphere.mass / volume;
    shape_def.baseMaterial.restitution = sphere.bounce;
    shape_def.baseMaterial.friction = sphere.friction;
    shape_def.baseMaterial.rollingResistance = sphere.rolling_resistance;
    _ = body.createSphereShape(&shape_def, &.{ .center = .zero, .radius = sphere.radius });
    return fromBody(body);
}

/// Adds a hull moved by gravity and collisions, checked along its whole path
/// each step as a sphere is. Fails when its points span no volume.
pub fn addDynamicHull(world: *PhysicsWorld, hull: Hull) error{InvalidHull}!BodyId {
    std.debug.assert(hull.mass > 0);
    const shape = try hullOf(hull.points);
    defer shape.destroy();
    var def = b3.defaultBodyDef();
    def.type = .dynamic;
    def.position = convert.toPos(hull.pose.position);
    def.rotation = convert.quatToB3(hull.pose.rotation);
    def.isBullet = true;
    const body = world.id.createBody(&def);
    var shape_def = b3.defaultShapeDef();
    shape_def.density = hull.mass / shape.computeMass(1).mass;
    shape_def.baseMaterial.restitution = hull.bounce;
    shape_def.baseMaterial.friction = hull.friction;
    _ = body.createHullShape(&shape_def, shape);
    // The shape moves the body's middle, whose velocity this is.
    body.setLinearVelocity(convert.toB3(hull.velocity));
    body.setAngularVelocity(convert.toB3(hull.spin));
    return fromBody(body);
}

/// Removes a body and its shapes; `id` is invalid afterwards.
pub fn removeBody(world: *PhysicsWorld, id: BodyId) void {
    _ = world;
    toBody(id).destroy();
}

/// The body's origin in world space.
pub fn position(world: *const PhysicsWorld, id: BodyId) Vec3 {
    _ = world;
    return convert.fromPos(toBody(id).getPosition());
}

/// How the body is turned; unit length.
pub fn rotation(world: *const PhysicsWorld, id: BodyId) Quat {
    _ = world;
    const turned = toBody(id).getRotation();
    return .{ .x = turned.v.x, .y = turned.v.y, .z = turned.v.z, .w = turned.s };
}

/// Puts the body's origin at `center` at once, keeping how it is turned and
/// how it moves.
pub fn setPosition(world: *PhysicsWorld, id: BodyId, center: Vec3) void {
    _ = world;
    const body = toBody(id);
    body.setTransform(convert.toPos(center), body.getRotation());
}

/// The body's velocity in m/s.
pub fn linearVelocity(world: *const PhysicsWorld, id: BodyId) Vec3 {
    _ = world;
    return convert.fromB3(toBody(id).getLinearVelocity());
}

/// Sets a dynamic body's velocity in m/s, waking it.
pub fn setLinearVelocity(world: *PhysicsWorld, id: BodyId, velocity: Vec3) void {
    _ = world;
    const body = toBody(id);
    body.setLinearVelocity(convert.toB3(velocity));
    body.setAwake(true);
}

fn toBody(id: BodyId) b3.Body {
    return .load(@backingInt(id));
}

fn fromBody(body: b3.Body) BodyId {
    return @fromBackingInt(@intCast(body.store()));
}

const testing = std.testing;
const test_tick_seconds = 1.0 / 128.0;

fn v(x: f32, y: f32, z: f32) Vec3 {
    return .{ .x = x, .y = y, .z = z };
}

/// The eight corners of a box `half` metres from its centre each way.
fn boxCorners(half: Vec3) [8]Vec3 {
    var corners: [8]Vec3 = undefined;
    for (&corners, 0..) |*corner, i| {
        corner.* = v(
            if (i & 1 == 0) -half.x else half.x,
            if (i & 2 == 0) -half.y else half.y,
            if (i & 4 == 0) -half.z else half.z,
        );
    }
    return corners;
}

test "a dynamic sphere falls onto a static box and comes to rest on top" {
    var world = PhysicsWorld.init(.{ .gravity = 20 });
    defer world.deinit();
    const box_top = 0.5;
    _ = world.addStaticBox(.zero, v(5, box_top, 5));
    const radius = 0.25;
    const ball = world.addDynamicSphere(.{ .center = v(0, 3, 0), .radius = radius, .mass = 65 });

    for (0..16) |_| world.step(test_tick_seconds);
    try testing.expect(world.position(ball).y < 3);
    try testing.expect(world.linearVelocity(ball).y < 0);

    for (0..256) |_| world.step(test_tick_seconds);
    const rest = world.position(ball);
    try testing.expectApproxEqAbs(box_top + radius, rest.y, 0.02);
    try testing.expectApproxEqAbs(0, rest.x, 0.01);
    try testing.expectApproxEqAbs(0, world.linearVelocity(ball).length(), 0.05);
}

test "a tumbling plank with a ridge along its edges is thrown, and comes to rest on a flat side however it lands" {
    var world = PhysicsWorld.init(.{ .gravity = 20 });
    defer world.deinit();
    _ = world.addStaticBox(.zero, v(50, 0.5, 50));
    const half = v(0.02, 0.05, 0.3);
    const ahead = 0.1;
    var points: [12]Vec3 = undefined;
    for (0..2) |end| {
        const z = ahead + if (end == 0) half.z else -half.z;
        points[end * 6 ..][0..6].* = .{ v(0, half.y, z), v(0, -half.y, z), v(half.x, 0.6 * half.y, z), v(half.x, -0.6 * half.y, z), v(-half.x, 0.6 * half.y, z), v(-half.x, -0.6 * half.y, z) };
    }
    for (0..24) |i| {
        const turned: Quat = .fromAxisAngle(v(0.6, 0.8, 0), @as(f32, @floatFromInt(i)) * 0.7);
        const plank = try world.addDynamicHull(.{ .pose = .{ .position = v(0, 2, 0), .rotation = turned }, .points = &points, .velocity = v(1, 2, 12), .spin = v(16, 1, 0), .mass = 3, .bounce = 0.2 });
        try testing.expectApproxEqAbs(12, world.linearVelocity(plank).z, 0.01 + 16 * ahead);
        for (0..5 * 128) |_| world.step(test_tick_seconds);
        const resting = world.rotation(plank);
        const middle = world.position(plank).add(resting.rotate(v(0, 0, ahead)));
        try testing.expectApproxEqAbs(0.5 + half.x, middle.y, 0.02);
        try testing.expectApproxEqAbs(1, @abs(resting.rotate(v(1, 0, 0)).y), 0.02);
        try testing.expectApproxEqAbs(0, world.linearVelocity(plank).length(), 0.05);
        world.removeBody(plank);
    }
}

test "a removed box no longer stops a falling sphere" {
    var world = PhysicsWorld.init(.{ .gravity = 20 });
    defer world.deinit();
    const box = world.addStaticBox(.zero, v(5, 0.5, 5));
    const ball = world.addDynamicSphere(.{ .center = v(0, 2, 0), .radius = 0.25, .mass = 65 });
    world.removeBody(box);
    for (0..128) |_| world.step(test_tick_seconds);
    try testing.expect(world.position(ball).y < -1);
}

test "a bouncy sphere leaves a static mesh floor with part of its speed, and a dead one stays down" {
    var collision: CollisionWorld = .init(testing.allocator);
    defer collision.deinit();
    try collision.addMesh(&.{ v(-10, 0, -10), v(10, 0, -10), v(10, 0, 10), v(-10, 0, 10) }, &.{ .{ 0, 2, 1 }, .{ 0, 3, 2 } });
    var world = PhysicsWorld.init(.{ .gravity = 20 });
    defer world.deinit();
    world.addStaticMeshes(&collision);
    const radius = 0.05;
    const lively = world.addDynamicSphere(.{ .center = v(-1, 2, 0), .radius = radius, .mass = 0.4, .bounce = 0.5 });
    const dead = world.addDynamicSphere(.{ .center = v(1, 2, 0), .radius = radius, .mass = 0.4 });

    var lively_rebound: f32 = 0;
    var dead_rebound: f32 = 0;
    for (0..192) |_| {
        world.step(test_tick_seconds);
        lively_rebound = @max(lively_rebound, world.linearVelocity(lively).y);
        dead_rebound = @max(dead_rebound, world.linearVelocity(dead).y);
        try testing.expect(world.position(lively).y > 0 and world.position(dead).y > 0);
    }
    // It lands at about sqrt(2 * 20 * 1.95) = 8.8 m/s.
    try testing.expect(lively_rebound > 3 and lively_rebound < 5.5);
    try testing.expect(dead_rebound < 0.5);
}

test "a fast small sphere bounces back off a thin moving hull instead of passing through" {
    var world = PhysicsWorld.init(.{ .gravity = 0 });
    defer world.deinit();
    const door = try world.addMovingHull(&boxCorners(v(1, 1, 0.02)), .{ .position = v(0, 0, 5) });
    const ball = world.addDynamicSphere(.{ .center = .zero, .velocity = v(0, 0, 40), .radius = 0.04, .mass = 0.4, .bounce = 0.5 });
    for (0..64) |_| {
        world.moveBody(door, .{ .position = v(0, 0, 5) }, test_tick_seconds);
        world.step(test_tick_seconds);
        try testing.expect(world.position(ball).z < 5);
    }
    try testing.expect(world.linearVelocity(ball).z < -10);
}

test "a sphere resting on a moving hull rides up with it, and falls once the hull is disabled" {
    var world = PhysicsWorld.init(.{ .gravity = 20 });
    defer world.deinit();
    const lift = try world.addMovingHull(&boxCorners(v(1, 0.1, 1)), .{});
    const radius = 0.05;
    const ball = world.addDynamicSphere(.{ .center = v(0, 0.1 + radius, 0), .radius = radius, .mass = 0.4 });
    // Long enough at rest for the ball to fall asleep.
    for (0..512) |_| {
        world.moveBody(lift, .{}, test_tick_seconds);
        world.step(test_tick_seconds);
    }
    for (1..257) |tick| {
        const height = @as(f32, @floatFromInt(tick)) * 2.0 / 256.0;
        world.moveBody(lift, .{ .position = v(0, height, 0) }, test_tick_seconds);
        world.step(test_tick_seconds);
    }
    try testing.expectApproxEqAbs(2, world.position(lift).y, 0.001);
    try testing.expectApproxEqAbs(2.1 + radius, world.position(ball).y, 0.03);

    world.setBodyEnabled(lift, false);
    for (0..128) |_| world.step(test_tick_seconds);
    try testing.expect(world.position(ball).y < 0);
}

test "points that span no volume make no hull" {
    var world = PhysicsWorld.init(.{ .gravity = 20 });
    defer world.deinit();
    const flat = [_]Vec3{ v(0, 0, 0), v(1, 0, 0), v(1, 0, 1), v(0, 0, 1) };
    try testing.expectError(error.InvalidHull, world.addMovingHull(&flat, .{}));
    try testing.expectError(error.InvalidHull, world.addMovingHull(flat[0..3], .{}));
}

test "a sphere can be placed and sent off by hand" {
    var world = PhysicsWorld.init(.{ .gravity = 0 });
    defer world.deinit();
    const ball = world.addDynamicSphere(.{ .center = .zero, .radius = 0.05, .mass = 0.4 });
    world.setPosition(ball, v(3, 2, 1));
    world.setLinearVelocity(ball, v(0, 0, 1.28));
    for (0..100) |_| world.step(test_tick_seconds);
    const moved = world.position(ball);
    try testing.expectApproxEqAbs(3, moved.x, 1e-4);
    try testing.expectApproxEqAbs(2, moved.y, 1e-4);
    try testing.expectApproxEqAbs(2, moved.z, 0.01);
    try testing.expectApproxEqAbs(1, world.rotation(ball).w, 1e-4);
}
