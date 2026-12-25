//! How sound gets from anywhere to the listener: the shortest way to every
//! corner of a `CornerGraph`, worked out once per listener position, so a
//! sound only has to ask which corners it can reach. Costs almost the same for
//! one sound as for many, and every step of a path is a line tested against
//! the real walls, so a path never passes through one.

const std = @import("std");
const core = @import("core");
const CornerGraph = @import("CornerGraph.zig");
const Door = @import("Door.zig");
const TriangleTree = @import("TriangleTree.zig");

const AcousticGeometry = core.AcousticGeometry;
const Vec3 = core.math.Vec3;

/// Owns what it allocates; free with `deinit`. Keeps two answers, so that one
/// thread can `update` beside others asking `find`: guard `publish` and `find`
/// from each other. `tree`, `graph`, and `doors` must outlive it.
const Routes = @This();

/// Ways round one sound can have at once.
pub const ways_max = 2;

const bands = 3;
const none = std.math.maxInt(u32);
/// What a bend of a quarter turn costs each band, dB. Lows wrap round a corner
/// and highs do not, and no bend costs nothing, so a path fades in at a corner.
const bend_loss_db = [bands]f32{ 6, 12, 18 };
const quarter_turn = std.math.pi / 2.0;
/// Two ways closer than this are heard as one, as cos of the angle: about 25 deg.
const same_way_cosine = 0.906;
/// Further than this past the shortest way, m, a way adds nothing to hear.
const way_extra_length_max = 24;
/// Corners a sound tests for one that it can reach, nearest way first. High,
/// as from afar the shortest-looking ways can all start out of a sound's sight.
const source_rays_max = 2048;
const corners_on_path_max = 12;
/// What going through a shut door counts as, m: sound takes any open way
/// shorter than this first, and the door only when there is nothing else.
const shut_door_detour = 40;

/// One way round.
pub const Way = struct {
    /// How much of each band is left at the end of the path, before distance:
    /// lost bending round corners and passing through doors.
    gains: [bands]f32,
    /// Unit vector in the world, from the listener towards where it arrives from.
    direction: Vec3,
    /// How far the sound travelled, m.
    length: f32,
};

/// The shortest ways from one listener position.
const Answer = struct {
    listener: Vec3 = .zero,
    /// Metres from the listener to each corner, infinite if there is no way.
    distances: []f32,
    /// The corner before each on the way to the listener, or `none` for one it sees.
    previous: []u32,
    /// The edge each corner's way reaches the listener by.
    exits: []u32,
};

const Queued = struct { distance: f32, corner: u32 };

fn nearerFirst(_: void, a: Queued, b: Queued) std.math.Order {
    return std.math.order(a.distance, b.distance);
}

const Queue = std.PriorityQueue(Queued, void, nearerFirst);

/// A corner a sound might go by. Public for `find`'s working space.
pub const Candidate = struct { total: f32, corner: u32 };

gpa: std.mem.Allocator,
tree: *const TriangleTree,
graph: *const CornerGraph,
doors: []const Door,
/// Per door, the indices in `graph.links` of the links crossing it.
door_links: [][]const u32,
/// Per link, what shut doors add to its length right now.
link_detours: []f32,
answers: [2]Answer,
/// Index in `answers` of the one `find` reads.
current: u8 = 0,
queue: Queue,

pub fn init(gpa: std.mem.Allocator, tree: *const TriangleTree, graph: *const CornerGraph, doors: []const Door) std.mem.Allocator.Error!Routes {
    const count = graph.corners.len;
    const door_links = try linksThroughDoors(gpa, graph, doors);
    errdefer freeDoorLinks(gpa, door_links);
    const link_detours = try gpa.alloc(f32, graph.links.len);
    errdefer gpa.free(link_detours);
    var routes: Routes = .{ .gpa = gpa, .tree = tree, .graph = graph, .doors = doors, .door_links = door_links, .link_detours = link_detours, .answers = undefined, .queue = .initContext({}) };
    var made: usize = 0;
    errdefer for (routes.answers[0..made]) |answer| freeAnswer(gpa, answer);
    for (&routes.answers) |*answer| {
        answer.* = try allocAnswer(gpa, count);
        made += 1;
    }
    errdefer routes.queue.deinit(gpa);
    try routes.queue.ensureTotalCapacity(gpa, graph.links.len + count);
    return routes;
}

fn linksThroughDoors(gpa: std.mem.Allocator, graph: *const CornerGraph, doors: []const Door) std.mem.Allocator.Error![][]const u32 {
    const lists = try gpa.alloc([]const u32, doors.len);
    var made: usize = 0;
    errdefer {
        for (lists[0..made]) |list| gpa.free(list);
        gpa.free(lists);
    }
    for (lists, doors) |*list, door| {
        var crossing: std.ArrayList(u32) = .empty;
        errdefer crossing.deinit(gpa);
        for (graph.corners, 0..) |corner, index| {
            const first = graph.link_starts[index];
            for (graph.linksOf(@intCast(index)), first..) |link, link_index| {
                if (door.crosses(corner.position, graph.corners[link.to].position)) try crossing.append(gpa, @intCast(link_index));
            }
        }
        list.* = try crossing.toOwnedSlice(gpa);
        made += 1;
    }
    return lists;
}

fn freeDoorLinks(gpa: std.mem.Allocator, lists: [][]const u32) void {
    for (lists) |list| gpa.free(list);
    gpa.free(lists);
}

fn allocAnswer(gpa: std.mem.Allocator, count: usize) std.mem.Allocator.Error!Answer {
    const distances = try gpa.alloc(f32, count);
    errdefer gpa.free(distances);
    const previous = try gpa.alloc(u32, count);
    errdefer gpa.free(previous);
    const exits = try gpa.alloc(u32, count);
    @memset(distances, std.math.inf(f32));
    return .{ .distances = distances, .previous = previous, .exits = exits };
}

fn freeAnswer(gpa: std.mem.Allocator, answer: Answer) void {
    gpa.free(answer.distances);
    gpa.free(answer.previous);
    gpa.free(answer.exits);
}

pub fn deinit(routes: *Routes) void {
    for (routes.answers) |answer| freeAnswer(routes.gpa, answer);
    routes.queue.deinit(routes.gpa);
    freeDoorLinks(routes.gpa, routes.door_links);
    routes.gpa.free(routes.link_detours);
}

/// Works out every way to `listener`, without changing what `find` answers.
/// One thread at a time; follow with `publish`, and call again when a door moves.
pub fn update(routes: *Routes, listener: Vec3) void {
    const answer = &routes.answers[1 - routes.current];
    answer.listener = listener;
    @memset(answer.distances, std.math.inf(f32));
    routes.queue.clearRetainingCapacity();
    routes.setDetours();
    for (routes.graph.corners, 0..) |corner, index| {
        if (routes.tree.blocked(listener, corner.position)) continue;
        const distance = corner.position.sub(listener).length() + routes.detour(listener, corner.position);
        answer.distances[index] = distance;
        answer.previous[index] = none;
        answer.exits[index] = corner.edge;
        routes.queue.push(routes.gpa, .{ .distance = distance, .corner = @intCast(index) }) catch unreachable; // capacity set in `init`
    }
    while (routes.queue.pop()) |next| {
        if (next.distance > answer.distances[next.corner]) continue;
        const first = routes.graph.link_starts[next.corner];
        for (routes.graph.linksOf(next.corner), routes.link_detours[first..][0..routes.graph.linksOf(next.corner).len]) |link, link_detour| {
            const distance = next.distance + link.length + link_detour;
            if (distance >= answer.distances[link.to]) continue;
            answer.distances[link.to] = distance;
            answer.previous[link.to] = next.corner;
            answer.exits[link.to] = answer.exits[next.corner];
            routes.queue.push(routes.gpa, .{ .distance = distance, .corner = link.to }) catch unreachable; // each link is pushed once at most
        }
    }
}

fn setDetours(routes: *Routes) void {
    @memset(routes.link_detours, 0);
    for (routes.doors, routes.door_links) |door, links| {
        for (links) |index| routes.link_detours[index] += door.shut * shut_door_detour;
    }
}

/// What shut doors add to the straight line between two points.
fn detour(routes: *const Routes, from: Vec3, to: Vec3) f32 {
    var total: f32 = 0;
    for (routes.doors) |door| {
        if (door.shut > 0 and door.crosses(from, to)) total += door.shut * shut_door_detour;
    }
    return total;
}

/// Makes the last `update` the answer `find` gives.
pub fn publish(routes: *Routes) void {
    routes.current = 1 - routes.current;
}

/// How many corners a `find` needs `candidates` to hold.
pub fn candidatesLength(routes: *const Routes) usize {
    return routes.graph.corners.len;
}

/// Fills `ways` with the distinct ways from `source` to the listener, shortest
/// first, and returns how many there are. `candidates` is the caller's working
/// space, `candidatesLength` long, so threads can ask at once.
pub fn find(routes: *const Routes, source: Vec3, candidates: []Candidate, ways: *[ways_max]Way) usize {
    const answer = &routes.answers[routes.current];
    var count: usize = 0;
    for (routes.graph.corners, answer.distances, 0..) |corner, distance, index| {
        if (distance == std.math.inf(f32)) continue;
        candidates[count] = .{ .total = distance + corner.position.sub(source).length() + routes.detour(source, corner.position), .corner = @intCast(index) };
        count += 1;
    }
    std.mem.sort(Candidate, candidates[0..count], {}, shorterFirst);

    var found: usize = 0;
    var exits: [ways_max]u32 = undefined;
    for (candidates[0..@min(count, source_rays_max)]) |candidate| {
        if (found > 0 and candidate.total > ways[0].length + way_extra_length_max) break;
        const exit = answer.exits[candidate.corner];
        if (std.mem.indexOfScalar(u32, exits[0..found], exit) != null) continue;
        if (routes.tree.blocked(source, routes.graph.corners[candidate.corner].position)) continue;
        const way = routes.walk(answer, source, candidate.corner);
        if (isHeardAsOne(way, ways[0..found])) continue;
        ways[found] = way;
        exits[found] = exit;
        found += 1;
        if (found == ways_max) break;
    }
    return found;
}

fn shorterFirst(_: void, a: Candidate, b: Candidate) bool {
    return a.total < b.total;
}

fn isHeardAsOne(way: Way, others: []const Way) bool {
    for (others) |other| {
        if (way.direction.dot(other.direction) > same_way_cosine) return true;
    }
    return false;
}

/// The way from `source` through `first_corner` on to the listener.
fn walk(routes: *const Routes, answer: *const Answer, source: Vec3, first_corner: u32) Way {
    var points: [corners_on_path_max + 2]Vec3 = undefined;
    var edges: [corners_on_path_max + 2]u32 = undefined;
    points[0] = source;
    var count: usize = 1;
    var corner = first_corner;
    while (corner != none and count <= corners_on_path_max) : (corner = answer.previous[corner]) {
        points[count] = routes.graph.corners[corner].position;
        edges[count] = routes.graph.corners[corner].edge;
        count += 1;
    }
    points[count] = answer.listener;
    count += 1;
    routes.tighten(points[0..count], edges[0..count]);
    return routes.wayAlong(points[0..count]);
}

/// Slides each corner along its edge to where the path is shortest, as corners
/// only stand every so often. Fine as long as the path still gets through.
fn tighten(routes: *const Routes, points: []Vec3, edges: []const u32) void {
    var tightened: [corners_on_path_max + 2]Vec3 = undefined;
    @memcpy(tightened[0..points.len], points);
    for (0..2) |_| {
        for (1..points.len - 1) |index| {
            const edge = routes.graph.edges[edges[index]];
            tightened[index] = shortestPoint(edge, tightened[index - 1], tightened[index + 1]);
        }
    }
    for (tightened[0 .. points.len - 1], tightened[1..points.len]) |from, to| {
        if (routes.tree.blocked(from, to)) return;
    }
    @memcpy(points, tightened[0..points.len]);
}

/// Where on `edge` a line from `before` to `after` by way of it is shortest.
fn shortestPoint(edge: CornerGraph.Edge, before: Vec3, after: Vec3) Vec3 {
    const span = edge.end.sub(edge.start);
    const length = span.length();
    if (length == 0) return edge.start;
    const along = span.scale(1 / length);
    const before_offset = before.sub(edge.start);
    const after_offset = after.sub(edge.start);
    const before_along = before_offset.dot(along);
    const after_along = after_offset.dot(along);
    const before_away = before_offset.sub(along.scale(before_along)).length();
    const after_away = after_offset.sub(along.scale(after_along)).length();
    const away = before_away + after_away;
    const place = if (away == 0) (before_along + after_along) / 2 else (before_along * after_away + after_along * before_away) / away;
    return edge.start.add(along.scale(std.math.clamp(place, 0, length)));
}

/// What `points`, from the source to the listener, make of a sound.
fn wayAlong(routes: *const Routes, points: []const Vec3) Way {
    var length: f32 = 0;
    var turned: f32 = 0;
    var gains: [bands]f32 = @splat(1);
    for (points[0 .. points.len - 1], points[1..]) |from, to| {
        length += to.sub(from).length();
        for (routes.doors) |door| {
            if (door.shut == 0 or !door.crosses(from, to)) continue;
            for (&gains, door.keeps()) |*gain, kept| gain.* *= kept;
        }
    }
    for (points[0 .. points.len - 2], points[1 .. points.len - 1], points[2..]) |before, at, after| {
        turned += angleBetween(at.sub(before), after.sub(at));
    }
    for (&gains, bend_loss_db) |*gain, loss| gain.* *= std.math.pow(f32, 10, -loss * (turned / quarter_turn) / 20);
    return .{ .gains = gains, .direction = points[points.len - 2].sub(points[points.len - 1]).normalized(), .length = length };
}

fn angleBetween(a: Vec3, b: Vec3) f32 {
    const lengths = a.length() * b.length();
    if (lengths == 0) return 0;
    return std.math.acos(std.math.clamp(a.dot(b) / lengths, -1, 1));
}

const testing = std.testing;
const test_map = @import("acoustic_test_map");

const TestWorld = struct {
    arena: std.heap.ArenaAllocator,
    geometry: *AcousticGeometry,
    tree: TriangleTree,
    graph: CornerGraph,

    fn init(world: *TestWorld) !void {
        world.arena = .init(testing.allocator);
        errdefer world.arena.deinit();
        world.geometry = try .create(testing.allocator, try test_map.create(world.arena.allocator()));
        errdefer world.geometry.destroy();
        world.tree = try .init(testing.allocator, world.geometry.world, world.geometry.surfaces);
        errdefer world.tree.deinit();
        world.graph = try .init(testing.allocator, world.geometry.world, &world.tree);
        errdefer world.graph.deinit();
        _ = try world.graph.link(testing.allocator, &world.tree, &.init(false));
    }

    fn deinit(world: *TestWorld) void {
        world.graph.deinit();
        world.tree.deinit();
        world.geometry.destroy();
        world.arena.deinit();
    }

    /// The shortest way from `source` to `listener`, or null if there is none.
    fn shortest(world: *TestWorld, doors: []const Door, source: Vec3, listener: Vec3) !?Way {
        var routes: Routes = try .init(testing.allocator, &world.tree, &world.graph, doors);
        defer routes.deinit();
        routes.update(listener);
        routes.publish();
        const candidates = try testing.allocator.alloc(Candidate, routes.candidatesLength());
        defer testing.allocator.free(candidates);
        var ways: [ways_max]Way = undefined;
        return if (routes.find(source, candidates, &ways) > 0) ways[0] else null;
    }
};

test "a way round aims at the end of the wall and fades as the corner gets sharper" {
    var world: TestWorld = undefined;
    try world.init();
    defer world.deinit();
    const source: Vec3 = .{ .x = 3, .y = 1.65, .z = -12 };
    const near_the_end = (try world.shortest(&.{}, source, .{ .x = -0.5, .y = 1.65, .z = -5 })).?;
    const hard_against_the_wall = (try world.shortest(&.{}, source, .{ .x = -0.5, .y = 1.65, .z = -8.8 })).?;
    try testing.expect(hard_against_the_wall.direction.x > 0.9);
    try testing.expect(hard_against_the_wall.gains[1] < near_the_end.gains[1]);
    try testing.expect(hard_against_the_wall.gains[2] < hard_against_the_wall.gains[0]);
}

test "sound takes an open way before a shut door, and the door when it opens" {
    var world: TestWorld = undefined;
    try world.init();
    defer world.deinit();
    const box: AcousticGeometry.Box = .{ .min = .{ .x = -15, .y = 0, .z = -9.1 }, .max = .{ .x = -13, .y = 2.5, .z = -8.9 } };
    var doors = [_]Door{.init(box, @splat(0.01), .{})};
    const source: Vec3 = .{ .x = -14, .y = 1.5, .z = -10 };
    const listener: Vec3 = .{ .x = -14, .y = 1.5, .z = -8 };

    const round_it = (try world.shortest(&doors, source, listener)).?;
    try testing.expect(round_it.gains[0] > 0.1);
    doors[0].move(null);
    const through_it = (try world.shortest(&doors, source, listener)).?;
    try testing.expect(through_it.length < round_it.length);
}
