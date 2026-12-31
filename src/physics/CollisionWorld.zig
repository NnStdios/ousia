//! World geometry and the collision queries the simulation runs against it:
//! ray casts, box casts, overlap tests, and box moves. The static map is one
//! body; each moving thing is a body of its own, placed by its owner.
//!
//! Lag compensation (design): players are not in a `CollisionWorld`. The
//! server keeps each player's hitboxes in a tick-indexed history (plain data,
//! owned by `sim`/`net`). A shot first calls `castRay` against the world to
//! find where the bullet stops, then tests the hitboxes rewound to the
//! shooter's view tick along the same ray, ignoring hits past the world
//! hit's `fraction`. That fraction is the only hook this type needs.

const std = @import("std");
const b3 = @import("box3d");
const math = @import("core").math;
const Vec3 = math.Vec3;
const convert = @import("convert.zig");
const body_cast = @import("body_cast.zig");

/// Owns one Box3D world holding triangle meshes; free with `deinit`. Units
/// are metres, Y is up. Counts against Box3D's limit of 128 worlds (shared
/// with `PhysicsWorld`). Not thread-safe.
pub const CollisionWorld = @This();

/// Most touching surfaces `moveBox` reports; extra ones are ignored.
pub const max_move_planes = 8;

const max_move_iterations = 4;
/// A move left shorter than this (metres) ends early.
const min_move_length = 0.0001;
/// How much (m) casts and overlap tests shrink a box on every side, so a box
/// exactly touching a surface counts as next to it, not inside it.
const box_margin = 0.001;
/// How much more than its push into a surface a move's path is turned away
/// from it. Exactly along the surface, rounding can leave the path aimed a
/// hair into it, which Box3D reports as a hit at once when resting that close.
const path_overbounce = 1.001;
/// A contact normal less aligned than this with the face it is taken from
/// marks an edge of the face.
const edge_contact_cos = 0.9999;
/// How far (m) a move sliding along a surface is lifted off it to retry a
/// ghost hit: beyond Box3D's contact gap, where edges no longer report.
const ghost_lift = 0.01;
/// As `ghost_lift`, where that much has no room: enough for rounding not to
/// find the surface.
const rounding_lift = 0.0005;
/// How much (m) a box is narrowed on each side to retry where not even that has room.
const narrowing = 0.002;
/// How far (m) a box found inside a surface is moved to get out of it, nearest first.
/// The first ones are finer than the room a box has between walls as far apart as it is wide.
const unstick_distances = [_]f32{ 0.0005, 0.001, 0.0015, 0.002, 0.0025, 0.003, 0.004, 0.006, 0.01, 0.016 };
/// How far (m) casts reach past their end. Box3D culls surfaces whose bounds
/// a sweep does not reach before it keeps the contact gap, so a short sweep
/// ending just short of a surface would otherwise close the gap to nothing.
const cast_reach = 0.01;
/// The share of a move that may point into a surface by rounding alone.
const rounding = 1e-3;

/// Shape category of the static map; Box3D's default shape is in every one.
const static_category: u64 = 1 << 0;
/// Shape category of moving bodies, so a query can ask for only them.
const moving_category: u64 = 1 << 1;
/// Shape category of static meshes that only boxes run into.
const boxes_only_category: u64 = 1 << 2;
/// Shape category of static meshes that keep everything in but the air.
const airy_category: u64 = 1 << 3;

/// A moving body. Plain data; valid for the world's lifetime.
pub const BodyId = enum(u16) {
    _,

    /// Index in the order the bodies were added.
    pub fn index(id: BodyId) u16 {
        return @backingInt(id);
    }
};

/// Where a moving body is.
pub const Pose = math.Pose;

fn toB3Transform(pose: Pose) b3.WorldTransform {
    return .{ .p = convert.toPos(pose.position), .q = convert.quatToB3(pose.rotation) };
}

/// The first surface a cast reaches.
pub const Hit = struct {
    /// World point on the surface.
    point: Vec3,
    /// Unit surface normal, pointing out of the geometry. Zero when the cast
    /// started overlapping it.
    normal: Vec3,
    /// How far along the cast's translation the hit is, from 0 to 1.
    fraction: f32,
    /// The box met an edge of the surface, though `normal` is the surface's own.
    at_edge: bool = false,
    /// The moving body hit, or null for the static map.
    body: ?BodyId = null,
};

/// An axis-aligned box placed relative to a query's origin.
pub const Box = struct {
    /// Metres from the centre to each face, per axis.
    half_extents: Vec3,
    /// The centre, relative to the query's origin.
    center: Vec3 = .zero,

    /// Signed distance from the box, less `box_margin`, placed at `origin`
    /// to `plane`: negative when part of it lies behind the plane.
    fn gapTo(box: Box, origin: Vec3, plane: Plane) f32 {
        const n = plane.normal;
        const h = box.half_extents;
        const reach = @abs(n.x) * h.x + @abs(n.y) * h.y + @abs(n.z) * h.z;
        return origin.add(box.center).sub(plane.point).dot(n) - reach + box_margin;
    }
};

/// A plane through `point` with unit `normal`.
const Plane = struct {
    normal: Vec3,
    point: Vec3,
};

/// The result of `moveBox`. Plain data.
pub const Move = struct {
    /// Where the box's origin ended up.
    position: Vec3,
    /// The input velocity with the parts pointing into hit surfaces removed.
    velocity: Vec3,
    normals: [max_move_planes]Vec3,
    normal_count: u8,

    /// Unit normals of the surfaces the move ran into, pointing toward the
    /// box, each once, with too-steep slopes made vertical as in the move.
    pub fn touching(move: *const Move) []const Vec3 {
        return move.normals[0..move.normal_count];
    }
};

/// A body placed by its owner, with what Box3D last heard about it.
const MovingBody = struct {
    body: b3.Body,
    pose: Pose,
    enabled: bool = true,
};

allocator: std.mem.Allocator,
world: b3.World,
body: b3.Body,
meshes: std.ArrayList(*b3.MeshData),
/// The entries of `meshes` that `addMesh` added, which `PhysicsWorld` shares.
static_meshes: std.ArrayList(*const b3.MeshData),
moving: std.ArrayList(MovingBody),

/// An empty world. `allocator` holds the list of loaded meshes.
pub fn init(allocator: std.mem.Allocator) CollisionWorld {
    var def = b3.defaultWorldDef();
    def.gravity = .zero;
    const world = b3.createWorld(&def);
    // Box3D only returns a null id past its world limit, which is a programming error.
    std.debug.assert(!world.isNull());
    return .{
        .allocator = allocator,
        .world = world,
        .body = world.createBody(&b3.defaultBodyDef()),
        .meshes = .empty,
        .static_meshes = .empty,
        .moving = .empty,
    };
}

/// Frees the world and every mesh loaded into it.
pub fn deinit(world: *CollisionWorld) void {
    // Mesh shapes point into their mesh data, so the world goes first.
    world.world.destroy();
    for (world.meshes.items) |mesh| mesh.destroy();
    world.meshes.deinit(world.allocator);
    world.static_meshes.deinit(world.allocator);
    world.moving.deinit(world.allocator);
}

pub const AddMeshError = error{ OutOfMemory, InvalidMesh };

/// Adds a static triangle mesh in world space. Meshes are one-sided: a
/// triangle `(a, b, c)` collides only from the side `(b - a) x (c - a)`
/// points to, so wind each triangle with that cross product pointing out of
/// the solid. The data is copied; the slices may be freed afterwards.
/// Returns `error.InvalidMesh` for empty input or out-of-range indices.
pub fn addMesh(world: *CollisionWorld, vertices: []const Vec3, triangles: []const [3]u32) AddMeshError!void {
    try world.static_meshes.ensureUnusedCapacity(world.allocator, 1);
    world.static_meshes.appendAssumeCapacity(try world.addStaticShape(vertices, triangles, static_category));
}

/// As `addMesh`, for walls that stop only boxes, which is what players are: rays go
/// through, and so do the bodies of a `PhysicsWorld`.
pub fn addBoxesOnlyMesh(world: *CollisionWorld, vertices: []const Vec3, triangles: []const [3]u32) AddMeshError!void {
    _ = try world.addStaticShape(vertices, triangles, boxes_only_category);
}

/// As `addMesh`, for what air, snow, and sound go through and nothing else does, such as a
/// fence, or the lid over a map that has the sky on it: only `castAiryRay` goes through.
pub fn addAiryMesh(world: *CollisionWorld, vertices: []const Vec3, triangles: []const [3]u32) AddMeshError!void {
    try world.static_meshes.ensureUnusedCapacity(world.allocator, 1);
    world.static_meshes.appendAssumeCapacity(try world.addStaticShape(vertices, triangles, airy_category));
}

fn addStaticShape(world: *CollisionWorld, vertices: []const Vec3, triangles: []const [3]u32, category: u64) AddMeshError!*const b3.MeshData {
    const mesh = try world.createMesh(vertices, triangles);
    var shape_def = b3.defaultShapeDef();
    shape_def.filter.categoryBits = category;
    _ = world.body.createMeshShape(&shape_def, mesh, .one);
    return mesh;
}

/// Adds a moving body with the shape of a triangle mesh in its own space,
/// wound as for `addMesh`, at `pose`. Casts and overlap tests see it; Box3D
/// builds no contacts for it, so `PhysicsWorld` has `addMovingHull` for its bodies.
pub fn addBody(world: *CollisionWorld, vertices: []const Vec3, triangles: []const [3]u32, pose: Pose) AddMeshError!BodyId {
    if (world.moving.items.len > std.math.maxInt(u16)) return error.InvalidMesh;
    try world.moving.ensureUnusedCapacity(world.allocator, 1);
    const mesh = try world.createMesh(vertices, triangles);

    var body_def = b3.defaultBodyDef();
    body_def.type = .kinematic;
    body_def.position = convert.toPos(pose.position);
    body_def.rotation = convert.quatToB3(pose.rotation);
    const id: BodyId = @fromBackingInt(@intCast(world.moving.items.len));
    // Zero means no body in `bodyOf`.
    body_def.userData = @ptrFromInt(id.index() + 1);
    const body = world.world.createBody(&body_def);
    var shape_def = b3.defaultShapeDef();
    shape_def.filter.categoryBits = moving_category;
    _ = body.createMeshShape(&shape_def, mesh, .one);
    world.moving.appendAssumeCapacity(.{ .body = body, .pose = pose });
    return id;
}

/// Moves a body to `pose`. Cheap when it is already there.
pub fn setBodyPose(world: *CollisionWorld, id: BodyId, pose: Pose) void {
    const moving = &world.moving.items[id.index()];
    if (std.meta.eql(moving.pose, pose)) return;
    moving.pose = pose;
    moving.body.setTransform(convert.toPos(pose.position), convert.quatToB3(pose.rotation));
}

/// Takes a body out of every query, or puts it back.
pub fn setBodyEnabled(world: *CollisionWorld, id: BodyId, enabled: bool) void {
    const moving = &world.moving.items[id.index()];
    if (moving.enabled == enabled) return;
    moving.enabled = enabled;
    if (enabled) moving.body.enable() else moving.body.disable();
}

fn createMesh(world: *CollisionWorld, vertices: []const Vec3, triangles: []const [3]u32) AddMeshError!*b3.MeshData {
    if (vertices.len < 3 or triangles.len == 0) return error.InvalidMesh;
    if (vertices.len > std.math.maxInt(i32) or triangles.len > std.math.maxInt(i32) / 3) return error.InvalidMesh;
    for (triangles) |triangle| {
        for (triangle) |index| if (index >= vertices.len) return error.InvalidMesh;
    }
    try world.meshes.ensureUnusedCapacity(world.allocator, 1);

    var def = std.mem.zeroes(b3.MeshDef);
    // Both vector types are three packed f32s, and every index fits in an i32 (checked above).
    def.vertices = @ptrCast(vertices.ptr);
    def.vertexCount = @intCast(vertices.len);
    def.indices = @ptrCast(triangles.ptr);
    def.triangleCount = @intCast(triangles.len);
    var no_degenerates: [0]i32 = .{};
    const mesh = b3.createMesh(&def, &no_degenerates) orelse return error.InvalidMesh;
    world.meshes.appendAssumeCapacity(mesh);
    return mesh;
}

comptime {
    std.debug.assert(@sizeOf(Vec3) == @sizeOf(b3.Vec3));
    std.debug.assert(@sizeOf([3]u32) == 3 * @sizeOf(i32));
}

/// The closest surface a ray from `origin` along `translation` hits, or
/// null. Surfaces facing away from the ray, and any the ray starts inside,
/// are not hit, and neither are walls that stop only boxes.
pub fn castRay(world: *const CollisionWorld, origin: Vec3, translation: Vec3) ?Hit {
    return world.castRayAt(origin, translation, ~boxes_only_category);
}

/// As `castRay`, but goes through what `addAiryMesh` added, as what falls from the sky does.
pub fn castAiryRay(world: *const CollisionWorld, origin: Vec3, translation: Vec3) ?Hit {
    return world.castRayAt(origin, translation, ~(boxes_only_category | airy_category));
}

fn castRayAt(world: *const CollisionWorld, origin: Vec3, translation: Vec3, categories: u64) ?Hit {
    var filter = b3.defaultQueryFilter();
    filter.maskBits = categories;
    const result = world.world.castRayClosest(convert.toPos(origin), convert.toB3(translation), filter);
    if (!result.hit) return null;
    return .{
        .point = convert.fromPos(result.point),
        .normal = convert.fromB3(result.normal),
        .fraction = result.fraction,
        .body = bodyOf(result.shapeId),
    };
}

/// The moving body `shape` belongs to, or null for the static map.
fn bodyOf(shape: b3.Shape) ?BodyId {
    const key = @intFromPtr(shape.getBody().getUserData());
    return if (key == 0) null else @fromBackingInt(@intCast(key - 1));
}

/// The closest surface `box`, placed at `origin`, hits when swept along
/// `translation`, or null (also for no translation). Surfaces facing away
/// from the sweep are not hit.
/// The sweep stops 1.5 to 4 mm short of the surface (Box3D's contact slop).
/// A box resting that close to a surface misses it when sweeping along or
/// away from it, so a box can slide along floors and walls. A box that
/// starts overlapping a surface hits it at fraction 0 with a zero normal.
pub fn castBox(world: *const CollisionWorld, box: Box, origin: Vec3, translation: Vec3) ?Hit {
    return world.castBoxIgnoring(box, origin, translation, null);
}

/// `castBox` that does not see the body `ignored`.
fn castBoxIgnoring(world: *const CollisionWorld, box: Box, origin: Vec3, translation: Vec3, ignored: ?BodyId) ?Hit {
    if (translation.length() == 0) return null;
    var nearby: NearbyCast = .{
        .world = world,
        .box = box,
        .origin = origin,
        .translation = translation,
        .ignored = ignored,
        .closest = castOne(world.body, .{}, box, origin, translation),
    };
    nearby.run();
    return nearby.closest;
}

/// `castBox` against the body `id` alone, whose pose is taken from the world.
pub fn castBoxAtBody(world: *const CollisionWorld, id: BodyId, box: Box, origin: Vec3, translation: Vec3) ?Hit {
    if (translation.length() == 0) return null;
    const moving = world.moving.items[id.index()];
    if (!moving.enabled) return null;
    var hit = castOne(moving.body, moving.pose, box, origin, translation) orelse return null;
    hit.body = id;
    return hit;
}

/// Casts a sweep at the moving bodies whose bounds it reaches, keeping the
/// closest hit, so the cost follows what is near it, not how many there are.
const NearbyCast = struct {
    world: *const CollisionWorld,
    box: Box,
    origin: Vec3,
    translation: Vec3,
    ignored: ?BodyId,
    closest: ?Hit,
    /// Bodies cast at so far.
    casts: u32 = 0,

    fn run(cast: *NearbyCast) void {
        if (cast.world.moving.items.len == 0) return;
        var filter = b3.defaultQueryFilter();
        filter.maskBits = moving_category;
        _ = cast.world.world.overlapAABB(sweepBounds(cast.box, cast.origin, cast.translation), filter, visit, cast);
    }

    fn visit(shape: b3.Shape, context: ?*anyopaque) callconv(.c) bool {
        const cast: *NearbyCast = @ptrCast(@alignCast(context.?));
        const id = bodyOf(shape).?; // the filter only lets moving bodies through
        if (cast.ignored == id) return true;
        cast.casts += 1;
        const hit = cast.world.castBoxAtBody(id, cast.box, cast.origin, cast.translation) orelse return true;
        if (cast.closest == null or hit.fraction < cast.closest.?.fraction) cast.closest = hit;
        return true;
    }
};

/// The world bounds of `box` at `origin` swept along `translation`.
fn sweepBounds(box: Box, origin: Vec3, translation: Vec3) b3.AABB {
    const center = origin.add(box.center);
    const end = center.add(translation);
    const reach = box.half_extents.add(.{ .x = cast_reach, .y = cast_reach, .z = cast_reach });
    return .{
        .lowerBound = .init(@min(center.x, end.x) - reach.x, @min(center.y, end.y) - reach.y, @min(center.z, end.z) - reach.z),
        .upperBound = .init(@max(center.x, end.x) + reach.x, @max(center.y, end.y) + reach.y, @max(center.z, end.z) + reach.z),
    };
}

/// One body's part of `castBox`, with the body at `pose`.
fn castOne(body: b3.Body, pose: Pose, box: Box, origin: Vec3, translation: Vec3) ?Hit {
    const length = translation.length();
    const stretch = (length + cast_reach) / length;
    var points: BoxPoints = undefined;
    const proxy = points.proxy(box);
    // Box3D only offers encroaching casts, the ones that let a resting box slide, per body.
    const result = body_cast.castShape(body, convert.toPos(origin), &proxy, convert.toB3(translation.scale(stretch)), b3.defaultQueryFilter(), 1, true, toB3Transform(pose));
    if (!result.hit) return null;
    const fraction = result.fraction * stretch;
    if (fraction >= 1) return null;
    const stopped = origin.add(translation.scale(fraction));
    const contact = convert.fromB3(result.normal);
    const face = trianglePlane(result.shapeId, result.triangleIndex, pose);
    const on_face = if (face) |plane| contact.dot(contact) > 0 and box.gapTo(stopped, plane) >= 0 else false;
    return .{
        .point = convert.fromPos(result.point),
        // Box3D reports the closest features' normal, which tilts anywhere at a triangle's edge.
        // A box wholly in front of the triangle's plane is stopped by that plane, as by a Quake brush face.
        .normal = if (on_face) face.?.normal else contact,
        .fraction = fraction,
        .at_edge = on_face and contact.dot(face.?.normal) < edge_contact_cos,
    };
}

/// `castBox` for a move, skipping ghost hits: a box resting within Box3D's
/// contact gap of a surface and sliding along it hits the edges between the
/// surface's triangles, or by rounding the surface itself, though the move never
/// goes into it. Such a sweep is retried from a little off the surface.
fn castMove(world: *const CollisionWorld, box: Box, origin: Vec3, translation: Vec3, ignored: ?BodyId) ?Hit {
    const hit = world.castBoxIgnoring(box, origin, translation, ignored) orelse return null;
    if (!isGhost(hit, translation)) return hit;
    for ([_]f32{ ghost_lift, rounding_lift }) |lift| {
        const lifted = origin.add(hit.normal.scale(lift));
        if (world.overlapsIgnoring(box, lifted, ignored)) continue;
        const retry = world.castBoxIgnoring(box, lifted, translation, ignored) orelse return null;
        if (retry.normal.dot(retry.normal) > 0 and !isGhost(retry, translation)) return retry;
    }
    // Between walls with no room to spare. A hair too far into what lies ahead is undone by `unstick`.
    var narrow = box;
    narrow.half_extents.x -= narrowing;
    narrow.half_extents.z -= narrowing;
    const retry = world.castBoxIgnoring(narrow, origin, translation, ignored) orelse return null;
    return if (retry.normal.dot(retry.normal) == 0) hit else retry;
}

/// Whether `translation` never goes into the surface it is said to hit.
fn isGhost(hit: Hit, translation: Vec3) bool {
    if (hit.normal.dot(hit.normal) == 0) return false;
    return (hit.at_edge or hit.fraction == 0) and translation.dot(hit.normal) >= -rounding * translation.length();
}

/// The nearest place to `origin` found where `box` is inside nothing and can begin
/// `translation`, or null when it is in too deep.
fn unstick(world: *const CollisionWorld, box: Box, origin: Vec3, translation: Vec3, ignored: ?BodyId) ?Vec3 {
    for (unstick_distances) |distance| {
        for ([_]f32{ 0, 1, -1 }) |y| for ([_]f32{ 0, 1, -1 }) |x| for ([_]f32{ 0, 1, -1 }) |z| {
            const place = origin.add((Vec3{ .x = x, .y = y, .z = z }).scale(distance));
            if (world.overlapsIgnoring(box, place, ignored)) continue;
            const hit = world.castBoxIgnoring(box, place, translation, ignored) orelse return place;
            if (hit.normal.dot(hit.normal) > 0) return place;
        };
    }
    return null;
}

/// Whether `box`, placed at `origin`, reaches more than 1 mm into any
/// surface; exactly touching does not count. A box wholly
/// enclosed by a mesh without touching a triangle does not count.
pub fn overlaps(world: *const CollisionWorld, box: Box, origin: Vec3) bool {
    return world.overlapsIgnoring(box, origin, null);
}

/// As `overlaps`, with what `addMesh` and `addAiryMesh` added alone: moving bodies and walls that stop
/// only boxes do not count.
pub fn overlapsStatic(world: *const CollisionWorld, box: Box, origin: Vec3) bool {
    var filter = b3.defaultQueryFilter();
    filter.maskBits = static_category | airy_category;
    return world.overlapsFiltered(box, origin, filter, null);
}

fn overlapsIgnoring(world: *const CollisionWorld, box: Box, origin: Vec3, ignored: ?BodyId) bool {
    return world.overlapsFiltered(box, origin, b3.defaultQueryFilter(), ignored);
}

fn overlapsFiltered(world: *const CollisionWorld, box: Box, origin: Vec3, filter: b3.QueryFilter, ignored: ?BodyId) bool {
    var points: BoxPoints = undefined;
    const proxy = points.proxy(box);
    var search: OverlapSearch = .{ .ignored = ignored };
    _ = world.world.overlapShape(convert.toPos(origin), &proxy, filter, OverlapSearch.visit, &search);
    return search.found;
}

const OverlapSearch = struct {
    ignored: ?BodyId,
    found: bool = false,

    fn visit(shape: b3.Shape, context: ?*anyopaque) callconv(.c) bool {
        const search: *OverlapSearch = @ptrCast(@alignCast(context.?));
        if (search.ignored != null and bodyOf(shape) == search.ignored) return true;
        search.found = true;
        return false;
    }
};

/// Whether `box`, placed at `origin`, reaches more than 1 mm into body `id`.
pub fn overlapsBody(world: *const CollisionWorld, id: BodyId, box: Box, origin: Vec3) bool {
    const moving = world.moving.items[id.index()];
    if (!moving.enabled) return false;
    var points: BoxPoints = undefined;
    const proxy = points.proxy(box);
    return body_cast.overlapShape(moving.body, convert.toPos(origin), &proxy, b3.defaultQueryFilter(), toB3Transform(moving.pose));
}

/// Fills `out` with the moving bodies whose bounds come within `reach` (m) of
/// `box` at `origin`, and returns how many fit; any more are left out.
pub fn bodiesNear(world: *const CollisionWorld, box: Box, origin: Vec3, reach: f32, out: []BodyId) []BodyId {
    if (world.moving.items.len == 0) return out[0..0];
    var bigger = box;
    bigger.half_extents = box.half_extents.add(.{ .x = reach, .y = reach, .z = reach });
    var search: NearbySearch = .{ .out = out };
    var filter = b3.defaultQueryFilter();
    filter.maskBits = moving_category;
    _ = world.world.overlapAABB(sweepBounds(bigger, origin, .zero), filter, NearbySearch.visit, &search);
    return out[0..search.count];
}

const NearbySearch = struct {
    out: []BodyId,
    count: usize = 0,

    fn visit(shape: b3.Shape, context: ?*anyopaque) callconv(.c) bool {
        const search: *NearbySearch = @ptrCast(@alignCast(context.?));
        if (search.count == search.out.len) return false;
        search.out[search.count] = bodyOf(shape).?; // the filter only lets moving bodies through
        search.count += 1;
        return true;
    }
};

/// Backing storage for a box's Box3D proxy, which points into it.
const BoxPoints = struct {
    points: [8]b3.Vec3,

    fn proxy(storage: *BoxPoints, box: Box) b3.ShapeProxy {
        const h = box.half_extents.sub(.{ .x = box_margin, .y = box_margin, .z = box_margin });
        const c = box.center;
        for (&storage.points, 0..) |*corner, i| {
            corner.* = .init(
                c.x + if (i & 1 == 0) -h.x else h.x,
                c.y + if (i & 2 == 0) -h.y else h.y,
                c.z + if (i & 4 == 0) -h.z else h.z,
            );
        }
        return .init(&storage.points, 0);
    }
};

/// Moves `box` from `origin` by `translation`, sliding along whatever it
/// runs into instead of stopping, and removes the parts of `velocity` that
/// point into those surfaces, as Quake and CS move their box hull. Applies
/// no gravity or friction; the caller turns its velocity into
/// `translation`. Upward-facing surfaces whose normal's y is below
/// `walkable_normal_y` block like vertical walls, so a walker cannot climb
/// them; 0 slides up any slope. Above 0, walkable surfaces steer the move
/// but leave `velocity` alone: a walker's velocity stays horizontal, and
/// only walls take speed off it. A box that starts a hair inside a surface is
/// first moved out of it, by less than 3 cm.
pub fn moveBox(world: *const CollisionWorld, box: Box, origin: Vec3, translation: Vec3, velocity: Vec3, walkable_normal_y: f32) Move {
    return world.moveBoxIgnoring(box, origin, translation, velocity, walkable_normal_y, null);
}

/// `moveBox` that does not see the body `ignored`: the one carrying or
/// pushing the box.
pub fn moveBoxIgnoring(world: *const CollisionWorld, box: Box, origin: Vec3, translation: Vec3, velocity: Vec3, walkable_normal_y: f32, ignored: ?BodyId) Move {
    var move: Move = .{ .position = origin, .velocity = velocity, .normals = undefined, .normal_count = 0 };
    var clipping: [max_move_planes]Vec3 = undefined;
    var clipping_count: usize = 0;
    var time_left: f32 = 1;
    var remaining = translation;
    var was_stuck = false;
    for (0..max_move_iterations) |_| {
        if (remaining.length() < min_move_length) break;
        const hit = world.castMove(box, move.position, remaining, ignored) orelse {
            move.position = move.position.add(remaining);
            break;
        };
        move.position = move.position.add(remaining.scale(hit.fraction));
        time_left *= 1 - hit.fraction;
        if (hit.normal.dot(hit.normal) == 0) {
            if (was_stuck) break;
            was_stuck = true;
            move.position = world.unstick(box, move.position, remaining, ignored) orelse break;
            continue;
        }
        const plane = movePlane(hit.normal, walkable_normal_y);
        if (!containsNormal(move.touching(), plane)) {
            if (move.normal_count == max_move_planes) break;
            move.normals[move.normal_count] = plane;
            move.normal_count += 1;
            if (walkable_normal_y == 0 or plane.y < walkable_normal_y) {
                clipping[clipping_count] = plane;
                clipping_count += 1;
            }
        }
        remaining = clipToPlanes(translation, move.touching(), path_overbounce).scale(time_left);
    }
    move.velocity = clipToPlanes(velocity, clipping[0..clipping_count], 1);
    return move;
}

/// Whether `normals` holds one equal to `normal`, as two triangles of one
/// surface give.
fn containsNormal(normals: []const Vec3, normal: Vec3) bool {
    for (normals) |n| {
        if (n.dot(normal) > edge_contact_cos) return true;
    }
    return false;
}

/// The plane a move slides along for a surface with unit `normal`: too
/// steep to walk on is turned vertical, into a wall.
fn movePlane(normal: Vec3, walkable_normal_y: f32) Vec3 {
    if (normal.y <= 0 or normal.y >= walkable_normal_y) return normal;
    const horizontal: Vec3 = .{ .x = normal.x, .y = 0, .z = normal.z };
    const length = horizontal.length();
    return if (length == 0) normal else horizontal.scale(1 / length);
}

/// `vector` with the parts pointing into the unit `normals` removed, times
/// `overbounce`: slid along one plane, or along the crease of two that clears the
/// rest, as down a corner of many walls. Stops rather than turn back against
/// `vector`, which would jitter in corners.
fn clipToPlanes(vector: Vec3, normals: []const Vec3, overbounce: f32) Vec3 {
    if (normals.len == 0) return vector;
    for (normals, 0..) |normal, i| {
        const clipped = clipToPlane(vector, normal, overbounce);
        const fits = for (normals, 0..) |other, j| {
            if (j != i and clipped.dot(other) < -1e-6) break false;
        } else true;
        if (fits) return if (clipped.dot(vector) < 0) .zero else clipped;
    }
    var best: Vec3 = .zero;
    for (normals, 0..) |first, i| for (normals[i + 1 ..]) |second| {
        const crease = first.cross(second);
        const length = crease.length();
        if (length < 1e-6) continue;
        const direction = crease.scale(1 / length);
        const along = direction.scale(direction.dot(vector));
        if (along.length() <= best.length() or !clears(along, normals)) continue;
        best = along.add(first.add(second).scale(along.length() * (overbounce - 1)));
    };
    return best;
}

/// Whether `vector` points into none of `normals`, but for rounding.
fn clears(vector: Vec3, normals: []const Vec3) bool {
    return for (normals) |normal| {
        if (vector.dot(normal) < -rounding * vector.length()) break false;
    } else true;
}

/// `vector` with the part pointing into the plane with unit `normal`
/// removed `overbounce` times over.
fn clipToPlane(vector: Vec3, normal: Vec3, overbounce: f32) Vec3 {
    const into = vector.dot(normal);
    return if (into < 0) vector.sub(normal.scale(into * overbounce)) else vector;
}

/// The world plane of triangle `triangle_index` of mesh `shape` on a body at
/// `pose`, facing out of it, or null for other shapes.
fn trianglePlane(shape: b3.Shape, triangle_index: c_int, pose: Pose) ?Plane {
    if (triangle_index < 0 or shape.getType() != .mesh) return null;
    const mesh = shape.getMesh();
    const data = mesh.data orelse return null;
    const triangle = data.getTriangles()[@intCast(triangle_index)];
    const vertices = data.getVertices();
    const scale = mesh.scale;
    const a = vertices[@intCast(triangle.index1)].mul(scale);
    const b = vertices[@intCast(triangle.index2)].mul(scale);
    const c = vertices[@intCast(triangle.index3)].mul(scale);
    const normal = convert.fromB3(b.sub(a).cross(c.sub(a)).normalize());
    // A mirroring scale flips the winding, as in Box3D's own mesh queries.
    const outward = if (scale.x * scale.y * scale.z > 0) normal else normal.neg();
    // The mesh shape sits at its body's origin, so the pose takes mesh space to world space.
    return .{ .normal = pose.rotation.rotate(outward), .point = pose.apply(convert.fromB3(a)) };
}

const testing = std.testing;

/// A 2 m wide, 1 m deep, flat-topped slab as a moving body's mesh: a top
/// face at y = 0 and a -Z side, centred on its origin.
const slab_vertices = [_]Vec3{
    v(-1, 0, -0.5),  v(1, 0, -0.5),  v(1, 0, 0.5), v(-1, 0, 0.5),
    v(-1, -1, -0.5), v(1, -1, -0.5),
};
const slab_triangles = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 3, 2 }, .{ 0, 1, 5 }, .{ 0, 5, 4 } };
const unit_box: Box = .{ .half_extents = v(0.25, 0.25, 0.25) };

/// A quad whose front side (the side it collides on) roughly faces `front`.
const Quad = struct {
    corners: [4]Vec3,
    front: Vec3,
};

/// Adds `quads` as one mesh, winding each to face its `front`.
fn addQuads(world: *CollisionWorld, quads: []const Quad) !void {
    var vertices: [16]Vec3 = undefined;
    var triangles: [8][3]u32 = undefined;
    std.debug.assert(quads.len * 4 <= vertices.len);
    for (quads, 0..) |quad, q| {
        const c = quad.corners;
        @memcpy(vertices[q * 4 ..][0..4], &c);
        const base: u32 = @intCast(q * 4);
        const faces_front = c[1].sub(c[0]).cross(c[2].sub(c[0])).dot(quad.front) > 0;
        triangles[q * 2] = if (faces_front) .{ base, base + 1, base + 2 } else .{ base, base + 2, base + 1 };
        triangles[q * 2 + 1] = if (faces_front) .{ base, base + 2, base + 3 } else .{ base, base + 3, base + 2 };
    }
    try world.addMesh(vertices[0 .. quads.len * 4], triangles[0 .. quads.len * 2]);
}

fn v(x: f32, y: f32, z: f32) Vec3 {
    return .{ .x = x, .y = y, .z = z };
}

const floor_quad: Quad = .{ .corners = .{ v(-10, 0, -10), v(10, 0, -10), v(10, 0, 10), v(-10, 0, 10) }, .front = v(0, 1, 0) };
const wall_quad: Quad = .{ .corners = .{ v(5, 0, -10), v(5, 0, 10), v(5, 5, 10), v(5, 5, -10) }, .front = v(-1, 0, 0) };

const ramp_toe_z = 2.0;
const ramp_top_z = 8.0;
const ramp_angle = std.math.degreesToRadians(30.0);
const ramp_top_y = (ramp_top_z - ramp_toe_z) * std.math.tan(ramp_angle);
/// A 30 deg ramp rising along +Z, from the floor at x = -4 to the wall.
const ramp_quad: Quad = .{
    .corners = .{ v(-4, 0, ramp_toe_z), v(5, 0, ramp_toe_z), v(5, ramp_top_y, ramp_top_z), v(-4, ramp_top_y, ramp_top_z) },
    .front = v(0, 1, -1),
};
const ramp_normal = v(0, @cos(ramp_angle), -@sin(ramp_angle));

const surf_toe_x = -5.0;
const surf_top_x = -7.0;
const surf_angle = std.math.degreesToRadians(60.0);
const surf_top_y = (surf_toe_x - surf_top_x) * std.math.tan(surf_angle);
/// A 60 deg surf ramp rising toward -X.
const surf_quad: Quad = .{
    .corners = .{ v(surf_toe_x, 0, -10), v(surf_toe_x, 0, 10), v(surf_top_x, surf_top_y, 10), v(surf_top_x, surf_top_y, -10) },
    .front = v(1, 1, 0),
};
const surf_normal = v(@sin(surf_angle), @cos(surf_angle), 0);

/// Two 45 deg faces meeting in a V along the Z axis at the origin.
const trough_quads = [_]Quad{
    .{ .corners = .{ v(0, 0, -5), v(0, 0, 5), v(5, 5, 5), v(5, 5, -5) }, .front = v(-1, 1, 0) },
    .{ .corners = .{ v(0, 0, -5), v(0, 0, 5), v(-5, 5, 5), v(-5, 5, -5) }, .front = v(1, 1, 0) },
};

const player_half_width: f32 = 0.4;
const player_height: f32 = 1.8;
/// A standing player with its origin at the feet.
const player: Box = .{
    .half_extents = v(player_half_width, player_height / 2, player_half_width),
    .center = v(0, player_height / 2, 0),
};
const tick_seconds = 1.0 / 128.0;
const gravity = 20.0;
/// A box comes to rest up to 5 mm from a surface (Box3D's contact slop).
const contact_tolerance = 0.006;

fn levelWorld() !CollisionWorld {
    var world: CollisionWorld = .init(testing.allocator);
    errdefer world.deinit();
    try addQuads(&world, &.{ floor_quad, wall_quad, ramp_quad, surf_quad });
    return world;
}

/// A box moved tick by tick under gravity, as player movement does.
const Walker = struct {
    position: Vec3,
    velocity: Vec3,
    last: ?Move = null,

    fn step(walker: *Walker, world: *const CollisionWorld) void {
        walker.velocity.y -= gravity * tick_seconds;
        const move = world.moveBox(player, walker.position, walker.velocity.scale(tick_seconds), walker.velocity, 0);
        walker.position = move.position;
        walker.velocity = move.velocity;
        walker.last = move;
    }

    fn holdHorizontal(walker: *Walker, world: *const CollisionWorld, x: f32, z: f32, ticks: usize) void {
        for (0..ticks) |_| {
            walker.velocity.x = x;
            walker.velocity.z = z;
            walker.step(world);
        }
    }

    /// Distance from the box's point deepest along -`normal` to the plane
    /// through `point` with unit `normal`: zero when touching.
    fn gap(walker: *const Walker, point: Vec3, normal: Vec3) f32 {
        return boxGap(walker.position, point, normal);
    }

    fn touches(walker: *const Walker, normal: Vec3) bool {
        for (walker.last.?.touching()) |n| {
            if (n.sub(normal).length() < 0.01) return true;
        }
        return false;
    }
};

/// Distance from `player` at `feet` to the plane through `point` with unit `normal`.
fn boxGap(feet: Vec3, point: Vec3, normal: Vec3) f32 {
    const h = player.half_extents;
    const reach = @abs(normal.x) * h.x + @abs(normal.y) * h.y + @abs(normal.z) * h.z;
    return feet.add(player.center).sub(point).dot(normal) - reach;
}

test "a ray hits the front of a surface at the right point and fraction" {
    var world = try levelWorld();
    defer world.deinit();
    const hit = world.castRay(v(1, 4, -3), v(0, -8, 0)).?;
    try testing.expectApproxEqAbs(0.5, hit.fraction, 1e-4);
    try testing.expectApproxEqAbs(0, hit.point.y, 1e-4);
    try testing.expectApproxEqAbs(1, hit.normal.y, 1e-4);
}

test "a ray misses when it stops short, points away, or meets a back face" {
    var world = try levelWorld();
    defer world.deinit();
    try testing.expectEqual(null, world.castRay(v(1, 4, -3), v(0, -3, 0)));
    try testing.expectEqual(null, world.castRay(v(1, 4, -3), v(0, 8, 0)));
    try testing.expectEqual(null, world.castRay(v(1, -1, -3), v(0, 4, 0)));
    try testing.expectEqual(null, world.castRay(v(6, 1, -3), v(-4, 0, 0)));
}

test "a ray through several surfaces reports the closest" {
    var world = try levelWorld();
    defer world.deinit();
    const hit = world.castRay(v(0, 1, -3), v(10, -1, 0)).?;
    try testing.expectApproxEqAbs(5, hit.point.x, 1e-4);
    try testing.expectApproxEqAbs(-1, hit.normal.x, 1e-4);
}

test "a box swept into a V trough stops resting on both faces" {
    var world: CollisionWorld = .init(testing.allocator);
    defer world.deinit();
    try addQuads(&world, &trough_quads);
    const box: Box = .{ .half_extents = v(0.5, 0.5, 0.5) };
    const hit = world.castBox(box, v(0, 3, 0), v(0, -3, 0)).?;
    // The bottom corners touch the faces at y = 0.5, so the centre stops at y = 1.
    try testing.expectApproxEqAbs(2.0 / 3.0, hit.fraction, 0.01);
}

test "a box cast misses when sweeping away from or alongside geometry" {
    var world = try levelWorld();
    defer world.deinit();
    try testing.expectEqual(null, world.castBox(player, v(0, 1, -5), v(0, 2, 0)));
    try testing.expectEqual(null, world.castBox(player, v(0, 1, -5), v(3, 0, 0)));
}

test "a box resting on the floor slides along it and lifts off it, but hits it moving down" {
    var world = try levelWorld();
    defer world.deinit();
    const drop = world.castBox(player, v(0, 1, -5), v(0, -2, 0)).?;
    const resting = v(0, 1 - 2 * drop.fraction, -5);
    try testing.expectApproxEqAbs(0, resting.y, contact_tolerance);
    try testing.expect(resting.y > 0);
    try testing.expectEqual(v(0, 1, 0), drop.normal);
    try testing.expectEqual(null, world.castBox(player, resting, v(0.1, 0, 0.1)));
    try testing.expectEqual(null, world.castBox(player, resting, v(0, 0.1, 0)));
    const down = world.castBox(player, resting, v(0.1, -0.1, 0)).?;
    try testing.expect(down.fraction < 0.05);
}

test "a box cast that starts overlapping a surface hits it at fraction zero with no normal" {
    var world = try levelWorld();
    defer world.deinit();
    const box: Box = .{ .half_extents = v(0.5, 0.5, 0.5) };
    const hit = world.castBox(box, v(0, 0.25, -5), v(0, -1, 0)).?;
    try testing.expectEqual(0, hit.fraction);
    try testing.expectEqual(Vec3.zero, hit.normal);
}

test "overlap finds boxes crossing a surface and ignores free space" {
    var world = try levelWorld();
    defer world.deinit();
    const box: Box = .{ .half_extents = v(0.5, 0.5, 0.5) };
    try testing.expect(world.overlaps(box, v(4.8, 2, -3)));
    try testing.expect(world.overlaps(box, v(0, 0.2, -3)));
    try testing.expect(!world.overlaps(box, v(0, 2, -3)));
    try testing.expect(!world.overlaps(box, v(0, -2, -3)));
    try testing.expect(!world.overlaps(player, v(0, 0.003, -3)));
    try testing.expect(world.overlaps(player, v(4.7, 1, -3)));
    try testing.expect(world.overlapsStatic(player, v(4.7, 1, -3)));
    try testing.expect(!world.overlapsStatic(box, v(0, 2, -3)));
}

test "addMesh rejects empty meshes and out-of-range indices" {
    var world: CollisionWorld = .init(testing.allocator);
    defer world.deinit();
    const vertices = [_]Vec3{ v(0, 0, 0), v(1, 0, 0), v(0, 0, 1) };
    try testing.expectError(error.InvalidMesh, world.addMesh(&vertices, &.{}));
    try testing.expectError(error.InvalidMesh, world.addMesh(vertices[0..2], &.{.{ 0, 1, 1 }}));
    try testing.expectError(error.InvalidMesh, world.addMesh(&vertices, &.{.{ 0, 1, 3 }}));
    try world.addMesh(&vertices, &.{.{ 0, 2, 1 }});
}

test "a box standing on the floor stays put and touches it" {
    var world = try levelWorld();
    defer world.deinit();
    var walker: Walker = .{ .position = v(0, 0.01, -5), .velocity = .zero };
    for (0..128) |_| walker.step(&world);
    try testing.expectApproxEqAbs(0, walker.position.y, contact_tolerance);
    try testing.expectApproxEqAbs(0, walker.velocity.length(), 0.01);
    try testing.expect(walker.touches(v(0, 1, 0)));
}

test "walking diagonally into a wall slides along it" {
    var world = try levelWorld();
    defer world.deinit();
    var walker: Walker = .{ .position = v(2, 0.01, 0), .velocity = .zero };
    walker.holdHorizontal(&world, 4, -4, 128);
    try testing.expectApproxEqAbs(5 - player_half_width, walker.position.x, contact_tolerance);
    try testing.expectApproxEqAbs(-4, walker.position.z, 0.05);
    try testing.expectApproxEqAbs(0, walker.velocity.x, 0.01);
    try testing.expectApproxEqAbs(-4, walker.velocity.z, 0.01);
    try testing.expect(walker.touches(v(-1, 0, 0)));
}

test "walking up a 30 degree ramp follows its surface" {
    var world = try levelWorld();
    defer world.deinit();
    var walker: Walker = .{ .position = v(0, 0.01, 0), .velocity = .zero };
    walker.holdHorizontal(&world, 0, 3, 256);
    try testing.expect(walker.position.z > ramp_toe_z + 3);
    try testing.expect(walker.position.y > 1.5);
    try testing.expectApproxEqAbs(0, walker.gap(v(0, 0, ramp_toe_z), ramp_normal), contact_tolerance);
    try testing.expectApproxEqAbs(0, walker.position.x, 0.01);
}

test "a walker's velocity keeps its speed up a walkable ramp and loses only the part into a wall" {
    var world = try levelWorld();
    defer world.deinit();
    const walkable = @cos(std.math.degreesToRadians(45.0));
    const feet_z = ramp_toe_z + 1;
    const on_ramp = v(0, (feet_z + player_half_width - ramp_toe_z) * @tan(ramp_angle) + 0.004, feet_z);
    const up_ramp = world.moveBox(player, on_ramp, v(0, 0, 3 * tick_seconds), v(0, 0, 3), walkable);
    try testing.expectEqual(v(0, 0, 3), up_ramp.velocity);
    try testing.expect(up_ramp.position.y > on_ramp.y);

    const at_wall = v(5 - player_half_width - 0.004, 0.004, -5);
    const into_wall = world.moveBox(player, at_wall, v(3, 0, 3).scale(tick_seconds), v(3, 0, 3), walkable);
    try testing.expectApproxEqAbs(0, into_wall.velocity.x, 1e-3);
    try testing.expectApproxEqAbs(3, into_wall.velocity.z, 1e-3);
    try testing.expect(into_wall.position.z > at_wall.z + 2 * tick_seconds);
}

test "a too-steep slope blocks a walker like a wall" {
    var world = try levelWorld();
    defer world.deinit();
    const walkable = @cos(std.math.degreesToRadians(45.0));
    var position = v(surf_toe_x + player_half_width + 0.5, 0.004, 0);
    var velocity = v(-4, 0, 0);
    for (0..64) |_| {
        const move = world.moveBox(player, position, velocity.scale(tick_seconds), velocity, walkable);
        position = move.position;
        velocity = move.velocity;
    }
    try testing.expectApproxEqAbs(0.004, position.y, 1e-4);
    try testing.expectApproxEqAbs(0, velocity.x, 1e-3);
}

test "pushing into the corner of a ramp and a wall slides up without sinking or sticking" {
    var world = try levelWorld();
    defer world.deinit();
    var walker: Walker = .{ .position = v(3, 0.01, 0), .velocity = .zero };
    walker.holdHorizontal(&world, 3, 3, 256);
    try testing.expectApproxEqAbs(5 - player_half_width, walker.position.x, contact_tolerance);
    try testing.expect(walker.position.z > ramp_toe_z + 3);
    try testing.expectApproxEqAbs(0, walker.gap(v(0, 0, ramp_toe_z), ramp_normal), contact_tolerance);
}

test "surfing a 60 degree ramp keeps sideways speed and stays on its face" {
    var world = try levelWorld();
    defer world.deinit();
    const toe = v(surf_toe_x, 0, 0);
    const start_height = 2.0;
    const edge_x = surf_toe_x - start_height / std.math.tan(surf_angle);
    const start = v(edge_x + player_half_width, start_height, 0).add(surf_normal.scale(0.004));
    const sideways_speed = 8.0;
    var walker: Walker = .{ .position = start, .velocity = v(0, 0, sideways_speed) };
    try testing.expectApproxEqAbs(0.004, walker.gap(toe, surf_normal), 1e-4);
    var lowest_y = walker.position.y;
    for (0..32) |_| {
        walker.step(&world);
        try testing.expectApproxEqAbs(0, walker.gap(toe, surf_normal), contact_tolerance);
        try testing.expect(walker.position.y <= lowest_y);
        lowest_y = walker.position.y;
    }
    try testing.expectApproxEqAbs(sideways_speed, walker.velocity.z, 0.01);
    try testing.expectApproxEqAbs(sideways_speed * 32 * tick_seconds, walker.position.z, 0.05);
    try testing.expect(walker.position.y < start_height - 0.3);
}

test "landing on a ledge's edge in the air zeroes the fall and slides past it" {
    var world: CollisionWorld = .init(testing.allocator);
    defer world.deinit();
    try addQuads(&world, &.{.{ .corners = .{ v(-10, 0, -10), v(10, 0, -10), v(10, 0, 0), v(-10, 0, 0) }, .front = v(0, 1, 0) }});
    const start = v(0, 0.03, player_half_width - 0.05);
    const velocity = v(0, -8, 8);
    const move = world.moveBox(player, start, velocity.scale(tick_seconds), velocity, 0);
    try testing.expectApproxEqAbs(0, move.velocity.y, 1e-4);
    try testing.expectEqual(8, move.velocity.z);
    try testing.expectApproxEqAbs(start.z + 8 * tick_seconds, move.position.z, 1e-3);
    try testing.expect(move.position.z - player_half_width > 0);
    try testing.expect(move.position.y > 0);
}

test "a body is hit where its pose puts it, and a new pose moves it" {
    var world = init(testing.allocator);
    defer world.deinit();
    const id = try world.addBody(&slab_vertices, &slab_triangles, .{ .position = v(0, 1, 0) });

    const first = world.castRay(v(0, 3, 0), v(0, -4, 0)) orelse return error.TestExpectedHit;
    try testing.expectApproxEqAbs(0.5, first.fraction, 1e-4);
    try testing.expectEqual(id, first.body.?);

    world.setBodyPose(id, .{ .position = v(0, 2, 0) });
    const moved = world.castBox(unit_box, v(0, 4, 0), v(0, -4, 0)) orelse return error.TestExpectedHit;
    try testing.expectEqual(id, moved.body.?);
    try testing.expectApproxEqAbs(1.75 / 4.0, moved.fraction, 2e-3);
    try testing.expectApproxEqAbs(1, moved.normal.y, 1e-4);
}

test "a turned body takes its surface's own normal and the static map stays bodiless" {
    var world = init(testing.allocator);
    defer world.deinit();
    try addQuads(&world, &.{floor_quad});
    const turned = math.Quat.fromAxisAngle(v(1, 0, 0), std.math.pi / 2.0);
    const id = try world.addBody(&slab_vertices, &slab_triangles, .{ .position = v(0, 3, -4), .rotation = turned });
    const hit = world.castBox(unit_box, v(0, 3, 0), v(0, 0, -6)) orelse return error.TestExpectedHit;
    try testing.expectEqual(id, hit.body.?);
    try testing.expectApproxEqAbs(1, hit.normal.z, 1e-4);
    const floor = world.castBox(unit_box, v(5, 3, 0), v(0, -6, 0)) orelse return error.TestExpectedHit;
    try testing.expectEqual(null, floor.body);
}

/// A tall wall through `at`, turned `angle` rad about Y from facing -Z.
fn turnedWall(at: Vec3, angle: f32) Quad {
    const along: Vec3 = v(@cos(angle), 0, -@sin(angle));
    const front: Vec3 = v(-@sin(angle), 0, -@cos(angle));
    const near = at.sub(along.scale(5));
    const far = at.add(along.scale(5));
    const down: Vec3 = v(0, -50, 0);
    const up: Vec3 = v(0, 50, 0);
    return .{ .corners = .{ near.add(down), near.add(up), far.add(up), far.add(down) }, .front = front };
}

/// How far `box` falls from `start` in 100 moves of 1/128 s, keeping the velocity
/// each move leaves it.
fn fallAlong(world: *const CollisionWorld, box: Box, start: Vec3, push: Vec3) f32 {
    var position = start;
    var velocity = push;
    for (0..100) |_| {
        velocity.y -= 20.0 / 128.0;
        const move = world.moveBox(box, position, velocity.scale(1.0 / 128.0), velocity, 0);
        position = move.position;
        velocity = move.velocity;
    }
    return start.y - position.y;
}

test "a box falls along a wall turned any way, wherever on the map it is" {
    const box: Box = .{ .half_extents = v(0.4, 0.9, 0.4) };
    for (0..720) |i| {
        const angle = std.math.degreesToRadians(@as(f32, @floatFromInt(i)) / 2);
        const at: Vec3 = v(@as(f32, @floatFromInt(i % 7)) * 11.3 - 40, 0, @as(f32, @floatFromInt(i % 11)) * 9.7 - 50);
        const wall = turnedWall(at, angle);
        var world: CollisionWorld = .init(testing.allocator);
        defer world.deinit();
        try addQuads(&world, &.{wall});
        const fallen = fallAlong(&world, box, at.add(wall.front.scale(0.8)), wall.front.scale(-6).add(wall.front.cross(v(0, 1, 0)).scale(0.5)));
        testing.expect(fallen > 5) catch |err| {
            std.debug.print("turned {d} rad at {any}: fell {d} m\n", .{ angle, at, fallen });
            return err;
        };
    }
}

test "a box falls down a shaft exactly as wide as it is, and out of a wall it is a hair inside" {
    const box: Box = .{ .half_extents = v(0.4, 0.9, 0.4) };
    for (0..72) |i| {
        const angle = std.math.degreesToRadians(@as(f32, @floatFromInt(i)) * 5);
        const at: Vec3 = v(20.8, 0, -31.2);
        const facing = turnedWall(at, angle).front;
        // Turned, its corners reach further, and get 1 cm more.
        const spare: f32 = if (i % 18 == 0) 0 else 0.01;
        const reach = 0.4 * (@abs(facing.x) + @abs(facing.z)) + spare;
        var world: CollisionWorld = .init(testing.allocator);
        defer world.deinit();
        try addQuads(&world, &.{ turnedWall(at.sub(facing.scale(reach)), angle), turnedWall(at.add(facing.scale(reach)), angle + std.math.pi) });
        for ([_]f32{ 0, 0.0009, -0.0009, 0.003, -0.003 }) |off| {
            const fallen = fallAlong(&world, box, at.add(facing.scale(off)), facing.scale(2));
            testing.expect(fallen > 5) catch |err| {
                std.debug.print("turned {d} rad, {d} m off: fell {d} m\n", .{ angle, off, fallen });
                return err;
            };
        }
    }
}

test "a box pushed into a corner of three walls still falls down it" {
    const box: Box = .{ .half_extents = v(0.4, 0.9, 0.4) };
    var world: CollisionWorld = .init(testing.allocator);
    defer world.deinit();
    const tau = std.math.tau;
    const at = v(23.2, 0, -44);
    // Walls on three sides, each through the corner of the box that reaches it.
    var walls: [3]Quad = undefined;
    for (&walls, [_]f32{ -0.7, 0, 0.7 }) |*wall, turn| {
        const front = turnedWall(at, tau / 8.0 + turn).front;
        wall.* = turnedWall(at.sub(front.scale(0.4 * (@abs(front.x) + @abs(front.z)))), tau / 8.0 + turn);
    }
    try addQuads(&world, &walls);
    const into = turnedWall(at, tau / 8.0).front.scale(-1);
    var position = at;
    var velocity: Vec3 = .zero;
    for (0..100) |_| {
        velocity = velocity.add(into).add(v(0, -20.0 / 128.0, 0));
        const move = world.moveBox(box, position, velocity.scale(1.0 / 128.0), velocity, 0);
        position = move.position;
        velocity = move.velocity;
    }
    try testing.expect(position.y < -5);
}

test "a disabled body is out of every query and an ignored one out of moves" {
    var world = init(testing.allocator);
    defer world.deinit();
    const id = try world.addBody(&slab_vertices, &slab_triangles, .{});
    const down = v(0, -2, 0);
    try testing.expect(world.castBox(unit_box, v(0, 1, 0), down) != null);
    try testing.expect(world.overlaps(unit_box, v(0, 0, 0)));
    try testing.expect(world.overlapsBody(id, unit_box, v(0, 0, 0)));
    try testing.expect(!world.overlapsStatic(unit_box, v(0, 0, 0)));
    try testing.expect(!world.overlapsBody(id, unit_box, v(0, 1, 0)));
    try testing.expectEqual(v(0, -1, 0), world.moveBoxIgnoring(unit_box, v(0, 1, 0), down, .zero, 0, id).position);

    world.setBodyEnabled(id, false);
    try testing.expectEqual(null, world.castBox(unit_box, v(0, 1, 0), down));
    try testing.expect(!world.overlaps(unit_box, v(0, 0, 0)));
    world.setBodyEnabled(id, true);
    try testing.expect(world.castRay(v(0, 1, 0), down) != null);
}

test "a sweep casts only at the bodies it reaches, however many there are" {
    var world = init(testing.allocator);
    defer world.deinit();
    try addQuads(&world, &.{floor_quad});
    const near = try world.addBody(&slab_vertices, &slab_triangles, .{ .position = v(0, 1, 0) });
    for (0..500) |i| {
        const far = v(200 + 4 * @as(f32, @floatFromInt(i % 50)), 1, 200 + 4 * @as(f32, @floatFromInt(i / 50)));
        _ = try world.addBody(&slab_vertices, &slab_triangles, .{ .position = far });
    }
    var nearby: NearbyCast = .{ .world = &world, .box = unit_box, .origin = v(0, 2, 0), .translation = v(0, -2, 0), .ignored = null, .closest = null };
    nearby.run();
    try testing.expectEqual(1, nearby.casts);
    try testing.expectEqual(near, nearby.closest.?.body.?);

    var found: [4]BodyId = undefined;
    try testing.expectEqualSlices(BodyId, &.{near}, world.bodiesNear(unit_box, v(0, 2, 0), 1, &found));
    try testing.expectEqual(0, world.bodiesNear(unit_box, v(5, 2, 5), 1, &found).len);
}

test "clipping against two planes slides along their crease, and against three stops" {
    const floor = v(0, 1, 0);
    const wall = v(-1, 0, 0);
    const back = v(0, 0, -1);
    try testing.expectEqual(v(0, 0, 3), clipToPlanes(v(2, -1, 3), &.{ floor, wall }, 1));
    try testing.expectEqual(v(2, 0, 3), clipToPlanes(v(2, -1, 3), &.{floor}, 1));
    try testing.expectEqual(Vec3.zero, clipToPlanes(v(2, -1, 3), &.{ floor, wall, back }, 1));
    try testing.expectEqual(v(-2, 1, 3), clipToPlanes(v(-2, 1, 3), &.{ floor, wall }, 1));
}

test "a wall that stops only boxes lets rays through" {
    var world: CollisionWorld = .init(testing.allocator);
    defer world.deinit();
    // Facing -Z at z = 5.
    const corners = [_]Vec3{ v(-5, -5, 5), v(-5, 5, 5), v(5, 5, 5), v(5, -5, 5) };
    try world.addBoxesOnlyMesh(&corners, &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } });
    const box: Box = .{ .half_extents = v(0.5, 0.5, 0.5) };
    const hit = world.castBox(box, .zero, v(0, 0, 10)).?;
    try testing.expectApproxEqAbs(0.45, hit.fraction, 1e-3);
    try testing.expect(world.overlaps(box, v(0, 0, 5)));
    try testing.expect(!world.overlapsStatic(box, v(0, 0, 5)));
    try testing.expectEqual(null, world.castRay(.zero, v(0, 0, 10)));
}

test "a lid of sky stops boxes and rays, but not what goes through the air" {
    var world: CollisionWorld = .init(testing.allocator);
    defer world.deinit();
    // Facing -Z at z = 5.
    const corners = [_]Vec3{ v(-5, -5, 5), v(-5, 5, 5), v(5, 5, 5), v(5, -5, 5) };
    try world.addAiryMesh(&corners, &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } });
    const box: Box = .{ .half_extents = v(0.5, 0.5, 0.5) };
    try testing.expect(world.castBox(box, .zero, v(0, 0, 10)) != null);
    try testing.expect(world.overlapsStatic(box, v(0, 0, 5)));
    try testing.expect(world.castRay(.zero, v(0, 0, 10)) != null);
    try testing.expectEqual(null, world.castAiryRay(.zero, v(0, 0, 10)));
}
