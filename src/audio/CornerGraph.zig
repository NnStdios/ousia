//! The corners sound can bend round in a world, and which of them see each
//! other. Built once from the geometry, in two steps as the second is slow, so
//! finding a way round at run time is a matter of walking it. Corners are the outside edges of solids and the
//! rims of lone surfaces, a point every so often along each.

const std = @import("std");
const core = @import("core");
const TriangleTree = @import("TriangleTree.zig");

const AcousticGeometry = core.AcousticGeometry;
const Vec3 = core.math.Vec3;

/// Owns what it allocates; free with `deinit`. Read-only once built.
const CornerGraph = @This();

/// How far corners stand along an edge, at most, m. `Routes` slides a path
/// along an edge afterwards, so this only has to find the right edge.
const corner_spacing = 2;
/// How far a corner stands off its edge, m, so lines to it do not graze the wall.
const corner_offset = 0.06;
/// Vertices this close are one, m, as neighbouring solids rarely share them.
const weld_distance = 0.001;
/// Faces this nearly flat form no corner, as cos of the angle: about 15 deg.
const flat_cosine = 0.966;
/// Corners further apart than this are not linked, m: far past any path's first hop.
const link_length_max = 60;
const faces_per_edge_max = 4;

/// A point sound can bend round.
pub const Corner = struct {
    position: Vec3,
    /// Index in `edges`.
    edge: u32,
};

/// A straight edge of a solid, moved out by `corner_offset`.
pub const Edge = struct { start: Vec3, end: Vec3 };

/// One way out of a corner.
pub const Link = struct {
    to: u32,
    length: f32,
};

arena: std.heap.ArenaAllocator,
corners: []const Corner,
edges: []const Edge,
/// `links[link_starts[i]..link_starts[i + 1]]` leave corner i.
link_starts: []const u32,
links: []const Link,

/// Finds the corners; no two are linked until `link`. `tree` must be `mesh`'s.
pub fn init(gpa: std.mem.Allocator, mesh: AcousticGeometry.Mesh, tree: *const TriangleTree) std.mem.Allocator.Error!CornerGraph {
    var graph: CornerGraph = .{ .arena = .init(gpa), .corners = &.{}, .edges = &.{}, .link_starts = &.{0}, .links = &.{} };
    errdefer graph.arena.deinit();
    const allocator = graph.arena.allocator();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    var corners: std.ArrayList(Corner) = .empty;
    var edges: std.ArrayList(Edge) = .empty;
    var faces = try collectFaces(scratch.allocator(), mesh);
    var entries = faces.iterator();
    while (entries.next()) |entry| {
        const offset = cornerDirection(entry.value_ptr.*) orelse continue;
        try addEdge(allocator, &corners, &edges, entry.value_ptr.start, entry.value_ptr.end, offset.scale(corner_offset), tree);
    }
    graph.corners = corners.items;
    graph.edges = edges.items;
    const starts = try allocator.alloc(u32, corners.items.len + 1);
    @memset(starts, 0);
    graph.link_starts = starts;
    return graph;
}

pub fn deinit(graph: *CornerGraph) void {
    graph.arena.deinit();
}

/// The way `corner_offset` points from an edge, or null if sound has no reason to bend there.
fn cornerDirection(shared: SharedEdge) ?Vec3 {
    if (shared.count == 1) return awayFromFace(shared);
    for (0..shared.count) |first| {
        for (first + 1..shared.count) |second| {
            const a = shared.faces[first];
            const b = shared.faces[second];
            if (a.normal.dot(b.normal) > flat_cosine) continue;
            const outward = a.normal.dot(b.opposite.sub(shared.start)) < 0;
            if (outward) return a.normal.add(b.normal).normalized();
        }
    }
    return null;
}

/// A lone surface's rim: on past the edge, in the surface's own plane.
fn awayFromFace(shared: SharedEdge) Vec3 {
    const along = shared.end.sub(shared.start);
    const face = shared.faces[0];
    const sideways = face.normal.cross(along).normalized();
    return if (sideways.dot(face.opposite.sub(shared.start)) > 0) sideways.neg() else sideways;
}

const Face = struct {
    normal: Vec3,
    /// The corner of the triangle that is not on the edge.
    opposite: Vec3,
};

const SharedEdge = struct {
    start: Vec3,
    end: Vec3,
    faces: [faces_per_edge_max]Face = undefined,
    count: u32 = 0,
};

const VertexKey = [3]i32;
const EdgeKey = [2]VertexKey;

fn weld(point: Vec3) VertexKey {
    return .{ @intFromFloat(@round(point.x / weld_distance)), @intFromFloat(@round(point.y / weld_distance)), @intFromFloat(@round(point.z / weld_distance)) };
}

fn isBefore(a: VertexKey, b: VertexKey) bool {
    return std.mem.order(i32, &a, &b) == .lt;
}

fn collectFaces(allocator: std.mem.Allocator, mesh: AcousticGeometry.Mesh) std.mem.Allocator.Error!std.AutoHashMapUnmanaged(EdgeKey, SharedEdge) {
    var faces: std.AutoHashMapUnmanaged(EdgeKey, SharedEdge) = .empty;
    for (mesh.triangles) |triangle| {
        const points = [3]Vec3{ mesh.vertices[triangle[0]], mesh.vertices[triangle[1]], mesh.vertices[triangle[2]] };
        const area = points[1].sub(points[0]).cross(points[2].sub(points[0]));
        if (area.lengthSq() == 0) continue;
        const normal = area.normalized();
        for (0..3) |side| {
            const start = points[side];
            const end = points[(side + 1) % 3];
            const from = weld(start);
            const to = weld(end);
            const key: EdgeKey = if (isBefore(from, to)) .{ from, to } else .{ to, from };
            const entry = try faces.getOrPutValue(allocator, key, .{ .start = start, .end = end });
            const shared = entry.value_ptr;
            if (shared.count == faces_per_edge_max) continue;
            shared.faces[shared.count] = .{ .normal = normal, .opposite = points[(side + 2) % 3] };
            shared.count += 1;
        }
    }
    return faces;
}

fn addEdge(allocator: std.mem.Allocator, corners: *std.ArrayList(Corner), edges: *std.ArrayList(Edge), start: Vec3, end: Vec3, offset: Vec3, tree: *const TriangleTree) std.mem.Allocator.Error!void {
    const edge: Edge = .{ .start = start.add(offset), .end = end.add(offset) };
    const length = end.sub(start).length();
    const steps: u32 = @intFromFloat(@max(@ceil(length / corner_spacing), 1));
    const index: u32 = @intCast(edges.items.len);
    var used = false;
    for (0..steps) |step| {
        const share = (@as(f32, @floatFromInt(step)) + 0.5) / @as(f32, @floatFromInt(steps));
        const position = edge.start.add(edge.end.sub(edge.start).scale(share));
        // Solids that touch hide most of each other's edges.
        if (tree.inside(position)) continue;
        try corners.append(allocator, .{ .position = position, .edge = index });
        used = true;
    }
    if (used) try edges.append(allocator, edge);
}

/// Links the corners that see each other: seconds of work for a big map, so
/// it is split over several threads. Returns false, with none linked, soon
/// after `stop` is set. Nothing else may use the graph meanwhile; `tree` must
/// be the one it was made with, and `gpa` thread-safe. Not again once it has returned true.
pub fn link(graph: *CornerGraph, gpa: std.mem.Allocator, tree: *const TriangleTree, stop: *const std.atomic.Value(bool)) std.mem.Allocator.Error!bool {
    const seen = try gpa.alloc([]const u32, graph.corners.len);
    @memset(seen, &.{});
    defer {
        for (seen) |list| gpa.free(list);
        gpa.free(seen);
    }
    var search: LinkSearch = .{ .gpa = gpa, .corners = graph.corners, .tree = tree, .stop = stop, .seen = seen };
    search.runOnThreads();
    if (search.out_of_memory.load(.monotonic)) return error.OutOfMemory;
    if (stop.load(.monotonic)) return false;
    try graph.storeLinks(seen);
    return true;
}

/// Turns what each corner sees among those after it into `links`, both ways.
fn storeLinks(graph: *CornerGraph, seen: []const []const u32) std.mem.Allocator.Error!void {
    const allocator = graph.arena.allocator();
    const starts = try allocator.alloc(u32, graph.corners.len + 1);
    @memset(starts, 0);
    for (seen, 0..) |list, from| {
        starts[from + 1] += @intCast(list.len);
        for (list) |to| starts[to + 1] += 1;
    }
    for (starts[1..], starts[0 .. starts.len - 1]) |*start, before| start.* += before;
    const links = try allocator.alloc(Link, starts[graph.corners.len]);
    const filled = try allocator.dupe(u32, starts[0..graph.corners.len]);
    for (seen, 0..) |list, from| {
        for (list) |to| {
            const length = graph.corners[to].position.sub(graph.corners[from].position).length();
            links[filled[from]] = .{ .to = to, .length = length };
            links[filled[to]] = .{ .to = @intCast(from), .length = length };
            filled[from] += 1;
            filled[to] += 1;
        }
    }
    graph.link_starts = starts;
    graph.links = links;
}

/// Finds which corners see each other. Each thread takes the next corner nobody has.
const LinkSearch = struct {
    gpa: std.mem.Allocator,
    corners: []const Corner,
    tree: *const TriangleTree,
    stop: *const std.atomic.Value(bool),
    /// Per corner, those after it that it sees, in order. Owned by the caller.
    seen: [][]const u32,
    next: std.atomic.Value(usize) = .init(0),
    out_of_memory: std.atomic.Value(bool) = .init(false),

    const helpers_max = 7;

    /// Uses up to half of the processor's threads, as a game is likely running.
    fn runOnThreads(search: *LinkSearch) void {
        var helpers: [helpers_max]std.Thread = undefined;
        const wanted = @min((std.Thread.getCpuCount() catch 1) / 2 -| 1, helpers_max);
        var started: usize = 0;
        while (started < wanted) : (started += 1) {
            // Fewer threads only take longer.
            helpers[started] = std.Thread.spawn(.{}, work, .{search}) catch break;
        }
        search.work();
        for (helpers[0..started]) |helper| helper.join();
    }

    fn work(search: *LinkSearch) void {
        while (!search.stop.load(.monotonic) and !search.out_of_memory.load(.monotonic)) {
            const index = search.next.fetchAdd(1, .monotonic);
            if (index >= search.corners.len) return;
            search.seen[index] = search.seenAfter(index) catch return search.out_of_memory.store(true, .monotonic);
        }
    }

    fn seenAfter(search: *const LinkSearch, index: usize) std.mem.Allocator.Error![]const u32 {
        var list: std.ArrayList(u32) = .empty;
        errdefer list.deinit(search.gpa);
        const position = search.corners[index].position;
        var last_blocker: ?u32 = null;
        for (search.corners[index + 1 ..], index + 1..) |other, other_index| {
            if (other.position.sub(position).length() > link_length_max) continue;
            if (!search.tree.blockedLike(position, other.position, &last_blocker)) try list.append(search.gpa, @intCast(other_index));
        }
        return list.toOwnedSlice(search.gpa);
    }
};

/// The corners linked to corner `index`.
pub fn linksOf(graph: *const CornerGraph, index: u32) []const Link {
    return graph.links[graph.link_starts[index]..graph.link_starts[index + 1]];
}

const testing = std.testing;
const test_map = @import("acoustic_test_map");

test "corners are linked both ways when nothing stands between them, and a stopped search links none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const geometry: *AcousticGeometry = try .create(testing.allocator, try test_map.create(arena.allocator()));
    defer geometry.destroy();
    var tree: TriangleTree = try .init(testing.allocator, geometry.world, geometry.surfaces);
    defer tree.deinit();
    var graph: CornerGraph = try .init(testing.allocator, geometry.world, &tree);
    defer graph.deinit();

    try testing.expect(!try graph.link(testing.allocator, &tree, &.init(true)));
    try testing.expectEqual(0, graph.linksOf(0).len);

    try testing.expect(try graph.link(testing.allocator, &tree, &.init(false)));
    for (graph.corners, 0..) |corner, index| {
        var links = graph.linksOf(@intCast(index));
        for (graph.corners, 0..) |other, other_index| {
            const length = other.position.sub(corner.position).length();
            const sees = other_index != index and length <= link_length_max and !tree.blocked(corner.position, other.position);
            const linked = links.len > 0 and links[0].to == other_index;
            try testing.expectEqual(sees, linked);
            if (linked) links = links[1..];
        }
        try testing.expectEqual(0, links.len);
    }
}
