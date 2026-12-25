//! Tells whether a straight line gets through a mesh, for the search for how
//! sound travels. A bounding volume tree, with no ties to any audio library.

const std = @import("std");
const core = @import("core");

const AcousticGeometry = core.AcousticGeometry;
const Vec3 = core.math.Vec3;

/// Owns what it allocates; free with `deinit`. Read-only once built, so any
/// number of threads may query it at once.
const TriangleTree = @This();

const leaf_triangles_max = 4;
/// Enough for a tree split down the middle of over 2^32 triangles.
const stack_size = 64;
/// How near a hit may be to a line's ends and still not count, m: a line starts
/// and ends in free space, sometimes close beside a wall.
const end_margin = 0.002;

const Node = struct {
    min: Vec3,
    max: Vec3,
    /// A leaf's first entry in `triangles`, or the first of a parent's two children.
    first: u32,
    /// Triangles in a leaf; 0 for a parent.
    count: u32,
};

const Triangle = struct {
    corner: Vec3,
    side_a: Vec3,
    side_b: Vec3,
    /// Part of a closed solid, so it counts towards `inside`.
    closed: bool,
};

gpa: std.mem.Allocator,
nodes: []Node,
triangles: []Triangle,

/// Copies `mesh`, which is only read during the call.
pub fn init(gpa: std.mem.Allocator, mesh: AcousticGeometry.Mesh, surfaces: []const AcousticGeometry.Surface) std.mem.Allocator.Error!TriangleTree {
    const triangles = try gpa.alloc(Triangle, mesh.triangles.len);
    errdefer gpa.free(triangles);
    for (triangles, mesh.triangles, mesh.surfaces) |*triangle, indices, surface| {
        const corner = mesh.vertices[indices[0]];
        triangle.* = .{
            .corner = corner,
            .side_a = mesh.vertices[indices[1]].sub(corner),
            .side_b = mesh.vertices[indices[2]].sub(corner),
            .closed = surfaces[surface].closed,
        };
    }
    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(gpa);
    if (triangles.len > 0) {
        try nodes.append(gpa, undefined);
        try split(gpa, &nodes, triangles, 0, 0);
    }
    return .{ .gpa = gpa, .nodes = try nodes.toOwnedSlice(gpa), .triangles = triangles };
}

pub fn deinit(tree: *TriangleTree) void {
    tree.gpa.free(tree.nodes);
    tree.gpa.free(tree.triangles);
}

/// Sorts `part`, which starts at `offset` in the whole list, into the node at `index`.
fn split(gpa: std.mem.Allocator, nodes: *std.ArrayList(Node), part: []Triangle, offset: u32, index: u32) std.mem.Allocator.Error!void {
    var low = part[0].corner;
    var high = low;
    for (part) |triangle| {
        for ([_]Vec3{ triangle.corner, triangle.corner.add(triangle.side_a), triangle.corner.add(triangle.side_b) }) |point| {
            low = .{ .x = @min(low.x, point.x), .y = @min(low.y, point.y), .z = @min(low.z, point.z) };
            high = .{ .x = @max(high.x, point.x), .y = @max(high.y, point.y), .z = @max(high.z, point.z) };
        }
    }
    if (part.len <= leaf_triangles_max) {
        nodes.items[index] = .{ .min = low, .max = high, .first = offset, .count = @intCast(part.len) };
        return;
    }
    const size = high.sub(low);
    const axis: Axis = if (size.x >= size.y and size.x >= size.z) .x else if (size.y >= size.z) .y else .z;
    std.mem.sort(Triangle, part, axis, centreIsLess);
    const middle: u32 = @intCast(part.len / 2);
    const first_child: u32 = @intCast(nodes.items.len);
    try nodes.appendNTimes(gpa, undefined, 2);
    nodes.items[index] = .{ .min = low, .max = high, .first = first_child, .count = 0 };
    try split(gpa, nodes, part[0..middle], offset, first_child);
    try split(gpa, nodes, part[middle..], offset + middle, first_child + 1);
}

const Axis = enum { x, y, z };

fn centreIsLess(axis: Axis, a: Triangle, b: Triangle) bool {
    return centreAlong(a, axis) < centreAlong(b, axis);
}

fn centreAlong(triangle: Triangle, axis: Axis) f32 {
    const doubled = triangle.side_a.add(triangle.side_b);
    return switch (axis) {
        .x => triangle.corner.x * 3 + doubled.x,
        .y => triangle.corner.y * 3 + doubled.y,
        .z => triangle.corner.z * 3 + doubled.z,
    };
}

/// Whether anything stands on the straight line between two world points.
pub fn blocked(tree: *const TriangleTree, from: Vec3, to: Vec3) bool {
    var counter: Crossings = .{ .stop_at_first = true };
    tree.cross(from, to, &counter);
    return counter.total > 0;
}

/// As `blocked`, for many lines from one point: tries the triangle that
/// blocked the last one first, as it often blocks the next too. Start with
/// `last` null.
pub fn blockedLike(tree: *const TriangleTree, from: Vec3, to: Vec3, last: *?u32) bool {
    if (last.*) |index| {
        const line = to.sub(from);
        if (hits(tree.triangles[index], from, line, lineMargin(line))) return true;
    }
    var counter: Crossings = .{ .stop_at_first = true };
    tree.cross(from, to, &counter);
    if (counter.total == 0) return false;
    last.* = counter.last_triangle;
    return true;
}

/// Whether `point` is within a closed solid. A lone surface has no inside, so
/// it does not count.
pub fn inside(tree: *const TriangleTree, point: Vec3) bool {
    // Tilted, so it does not run along the walls of a map built on a grid.
    const far = point.add(.{ .x = 137, .y = 1009, .z = 71 });
    var counter: Crossings = .{ .closed_only = true };
    tree.cross(point, far, &counter);
    return counter.total % 2 == 1;
}

const Crossings = struct {
    stop_at_first: bool = false,
    closed_only: bool = false,
    total: u32 = 0,
    /// Index in `triangles` of the last one crossed.
    last_triangle: u32 = undefined,
};

/// `end_margin` as a share of `line`.
fn lineMargin(line: Vec3) f32 {
    return end_margin / @max(line.length(), end_margin);
}

fn cross(tree: *const TriangleTree, from: Vec3, to: Vec3, counter: *Crossings) void {
    if (tree.nodes.len == 0) return;
    const line = to.sub(from);
    const margin = lineMargin(line);
    var stack: [stack_size]u32 = undefined;
    stack[0] = 0;
    var depth: usize = 1;
    while (depth > 0) {
        depth -= 1;
        const node = tree.nodes[stack[depth]];
        if (!touchesBox(node, from, line)) continue;
        if (node.count == 0) {
            stack[depth] = node.first;
            stack[depth + 1] = node.first + 1;
            depth += 2;
            continue;
        }
        for (tree.triangles[node.first..][0..node.count], node.first..) |triangle, index| {
            if (counter.closed_only and !triangle.closed) continue;
            if (!hits(triangle, from, line, margin)) continue;
            counter.total += 1;
            counter.last_triangle = @intCast(index);
            if (counter.stop_at_first) return;
        }
    }
}

fn touchesBox(node: Node, from: Vec3, line: Vec3) bool {
    var enter: f32 = 0;
    var leave: f32 = 1;
    const starts = [3]f32{ from.x, from.y, from.z };
    const steps = [3]f32{ line.x, line.y, line.z };
    const lows = [3]f32{ node.min.x, node.min.y, node.min.z };
    const highs = [3]f32{ node.max.x, node.max.y, node.max.z };
    for (starts, steps, lows, highs) |start, step, low, high| {
        if (step == 0) {
            if (start < low or start > high) return false;
            continue;
        }
        const first = (low - start) / step;
        const second = (high - start) / step;
        enter = @max(enter, @min(first, second));
        leave = @min(leave, @max(first, second));
        if (enter > leave) return false;
    }
    return true;
}

/// Moeller-Trumbore, against either face, between `margin` and 1 - `margin` along `line`.
fn hits(triangle: Triangle, from: Vec3, line: Vec3, margin: f32) bool {
    const across = line.cross(triangle.side_b);
    const determinant = triangle.side_a.dot(across);
    if (determinant == 0) return false;
    const inverse = 1 / determinant;
    const offset = from.sub(triangle.corner);
    const u = offset.dot(across) * inverse;
    if (u < 0 or u > 1) return false;
    const turned = offset.cross(triangle.side_a);
    const v = line.dot(turned) * inverse;
    if (v < 0 or u + v > 1) return false;
    const along = triangle.side_b.dot(turned) * inverse;
    return along > margin and along < 1 - margin;
}

const testing = std.testing;

/// A closed box from (-1, 0, -1) to (1, 2, 1), wound to face out.
const box_vertices = [_]Vec3{
    .{ .x = -1, .y = 0, .z = -1 }, .{ .x = 1, .y = 0, .z = -1 }, .{ .x = 1, .y = 0, .z = 1 }, .{ .x = -1, .y = 0, .z = 1 },
    .{ .x = -1, .y = 2, .z = -1 }, .{ .x = 1, .y = 2, .z = -1 }, .{ .x = 1, .y = 2, .z = 1 }, .{ .x = -1, .y = 2, .z = 1 },
};
const box_triangles = [_][3]u32{
    .{ 0, 1, 2 }, .{ 0, 2, 3 }, .{ 4, 6, 5 }, .{ 4, 7, 6 },
    .{ 0, 4, 5 }, .{ 0, 5, 1 }, .{ 1, 5, 6 }, .{ 1, 6, 2 },
    .{ 2, 6, 7 }, .{ 2, 7, 3 }, .{ 3, 7, 4 }, .{ 3, 4, 0 },
};

fn testTree(closed: bool) !TriangleTree {
    const surfaces = [_]AcousticGeometry.Surface{.{ .acoustic = .{}, .closed = closed }};
    const mesh: AcousticGeometry.Mesh = .{ .vertices = &box_vertices, .triangles = &box_triangles, .surfaces = &(@as([box_triangles.len]u32, @splat(0))) };
    return .init(testing.allocator, mesh, &surfaces);
}

test "a line is blocked by what stands on it, and not by what it passes" {
    var tree = try testTree(true);
    defer tree.deinit();
    try testing.expect(tree.blocked(.{ .x = -3, .y = 1, .z = 0 }, .{ .x = 3, .y = 1, .z = 0 }));
    try testing.expect(!tree.blocked(.{ .x = -3, .y = 1, .z = 1.1 }, .{ .x = 3, .y = 1, .z = 1.1 }));
    try testing.expect(!tree.blocked(.{ .x = -3, .y = 2.1, .z = 0 }, .{ .x = 3, .y = 2.1, .z = 0 }));
    try testing.expect(!tree.blocked(.{ .x = -3, .y = 1, .z = 0 }, .{ .x = -1.5, .y = 1, .z = 0 }));
}

test "a line ending right beside a wall is not stopped by it" {
    var tree = try testTree(true);
    defer tree.deinit();
    try testing.expect(!tree.blocked(.{ .x = -3, .y = 1, .z = 0 }, .{ .x = -1.001, .y = 1, .z = 0 }));
}

test "a point is inside a closed solid, and a lone surface has no inside" {
    var solid = try testTree(true);
    defer solid.deinit();
    try testing.expect(solid.inside(.{ .x = 0, .y = 1, .z = 0 }));
    try testing.expect(!solid.inside(.{ .x = 3, .y = 1, .z = 0 }));
    var open = try testTree(false);
    defer open.deinit();
    try testing.expect(!open.inside(.{ .x = 0, .y = 1, .z = 0 }));
}

test "an empty mesh blocks nothing" {
    var tree: TriangleTree = try .init(testing.allocator, .{}, &.{});
    defer tree.deinit();
    try testing.expect(!tree.blocked(.zero, .{ .x = 1, .y = 0, .z = 0 }));
}
