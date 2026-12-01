//! The corners sound can bend round in a world, and which of them see each
//! other. Built once from the geometry, so finding a way round at run time is
//! a matter of walking it. Corners are the outside edges of solids and the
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

/// Slow for a big map: not for the audio thread. `tree` must be `mesh`'s.
pub fn init(gpa: std.mem.Allocator, mesh: AcousticGeometry.Mesh, tree: *const TriangleTree) std.mem.Allocator.Error!CornerGraph {
    var graph: CornerGraph = .{ .arena = .init(gpa), .corners = &.{}, .edges = &.{}, .link_starts = &.{}, .links = &.{} };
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
    try graph.link(allocator, tree);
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

fn link(graph: *CornerGraph, allocator: std.mem.Allocator, tree: *const TriangleTree) std.mem.Allocator.Error!void {
    const starts = try allocator.alloc(u32, graph.corners.len + 1);
    var links: std.ArrayList(Link) = .empty;
    for (graph.corners, 0..) |corner, index| {
        starts[index] = @intCast(links.items.len);
        for (graph.corners, 0..) |other, other_index| {
            if (other_index == index) continue;
            const length = other.position.sub(corner.position).length();
            if (length > link_length_max) continue;
            if (!tree.blocked(corner.position, other.position)) try links.append(allocator, .{ .to = @intCast(other_index), .length = length });
        }
    }
    starts[graph.corners.len] = @intCast(links.items.len);
    graph.link_starts = starts;
    graph.links = links.items;
}

/// The corners linked to corner `index`.
pub fn linksOf(graph: *const CornerGraph, index: u32) []const Link {
    return graph.links[graph.link_starts[index]..graph.link_starts[index + 1]];
}
