//! A handle to a triangle mesh the renderer owns, uploaded once and drawn
//! any number of times: an index plus a generation, so a handle kept after
//! `Renderer.destroyMesh` is detected instead of drawing whatever reused
//! its slot. Plain data; copy it freely.

const std = @import("std");
const zpool = @import("zpool");
const math = @import("core").math;
const Vec2 = math.Vec2;
const Vec3 = math.Vec3;
const Aabb = math.Aabb;
const OrientedBox = @import("DrawList.zig").OrientedBox;
const FlatSide = @import("DrawList.zig").FlatSide;

/// Create with `Renderer.createMesh`, free with `Renderer.destroyMesh`.
pub const Mesh = @This();

/// Index bits plus generation bits; 65536 live meshes at most.
pub const Handle = zpool.Handle(index_bits, generation_bits, Mesh);

/// Bits of `Handle` that pick the slot; the backend sizes its pool with these.
pub const index_bits = 16;
/// Bits of `Handle` that tell reuses of one slot apart.
pub const generation_bits = 32 - index_bits;

/// One corner of a triangle, in the mesh's own space (metres, +Y up).
/// Faces with their own normal need their own vertices. Laid out as
/// `Vertex` in `shaders/scene.slang` reads it.
pub const Vertex = extern struct {
    position: Vec3,
    /// sRGB-encoded RGBA bytes, as colour pickers show them; see `rgb`.
    color: [4]u8,
    /// Unit length, pointing out of the surface.
    normal: Vec3,
    padding: u32 = 0,
    /// Texture coordinates, 0..1 across a texture from its top-left; repeats beyond.
    uv: Vec2 = .{ .x = 0, .y = 0 },
    /// Where the vertex falls on the world's lightmap, 0..1 across it; unused elsewhere.
    lightmap_uv: Vec2 = .{ .x = 0, .y = 0 },
    /// xyz is unit length along the surface, toward +U; the bitangent is
    /// `cross(normal, xyz) * w`, up the image. Only normal maps read it.
    tangent: [4]f32 = .{ 1, 0, 0, 1 },
};

/// How one vertex follows a skeleton. Laid out as `SkinWeights` in
/// `shaders/scene.slang` reads it.
pub const SkinWeights = extern struct {
    /// Indices into the joint matrices of a `DrawList.drawSkinned`.
    joints: [4]u16,
    /// Unsigned normalised (65535 is 1.0); they sum to 1.
    weights: [4]u16,
};

/// What to create. Triangles are `indices` taken three at a time; one
/// whose `(b - a) x (c - a)` points away from the camera is not drawn.
pub const Desc = struct {
    vertices: []const Vertex,
    /// Each below `vertices.len`; a whole number of triangles, at least one.
    indices: []const u32,
    /// One per vertex for a skinned mesh, in its bind pose, drawn with
    /// `DrawList.drawSkinned`; empty for any other mesh.
    skin: []const SkinWeights = &.{},
    /// For the log.
    name: []const u8,
};

handle: Handle,

/// The opaque colour written as `0xRRGGBB` (sRGB, as in a colour picker).
pub fn rgb(hex: u24) [4]u8 {
    return .{ @truncate(hex >> 16), @truncate(hex >> 8), @truncate(hex), 255 };
}

/// The box holding the vertices `indices` name, as `DrawList.Part.bounds`
/// takes it; null for none. `vertices` is a slice of `Vertex` or anything
/// else with a `position: Vec3`, and every index must be inside it.
pub fn indexedBounds(vertices: anytype, indices: []const u32) ?Aabb {
    if (indices.len == 0) return null;
    const first = vertices[indices[0]].position;
    var box: Aabb = .{ .min = first, .max = first };
    for (indices[1..]) |index| {
        const p = vertices[index].position;
        box = box.merged(.{ .min = p, .max = p });
    }
    return box;
}

/// The most triangle-vertex pairs `indexedConvex` compares before taking a
/// part as not convex, which is always safe: it keeps loading quick.
pub const convex_checks_max = 1 << 22;

/// Whether no line of sight crosses the front faces of the triangles
/// `indices` names twice, so `DrawList.Part.front_layers` is 1: every vertex
/// is on or behind every triangle's plane, its front being the side
/// `Desc` draws. A flat part is convex. Arguments as `indexedBounds` takes them.
pub fn indexedConvex(vertices: anytype, indices: []const u32) bool {
    const box = indexedBounds(vertices, indices) orelse return true;
    if ((indices.len / 3) * indices.len > convex_checks_max) return false;
    // Rounding in the file and in this sum, scaled to the part.
    const tolerance = 1e-4 * box.max.sub(box.min).length();
    var i: usize = 0;
    while (i + 3 <= indices.len) : (i += 3) {
        const a = vertices[indices[i]].position;
        const out = vertices[indices[i + 1]].position.sub(a).cross(vertices[indices[i + 2]].position.sub(a));
        const area = out.length();
        if (area <= 1e-12) continue;
        const normal = out.scale(1 / area);
        for (indices) |index| {
            if (vertices[index].position.sub(a).dot(normal) > tolerance) return false;
        }
    }
    return true;
}

/// Directions `indexedFrontLayers` looks along, spread over the sphere.
const front_layer_directions = 256;
/// Lines per direction, each way across the part.
const front_layer_lines = 32;

/// The most front faces of the triangles `indices` names that one line of
/// sight crosses, as `DrawList.Part.front_layers` takes it: 1 when
/// `indexedConvex`, else the most found along a grid of lines from many
/// directions, which may miss a thin spot; 0 when the part is too big to
/// look at. Arguments as `indexedBounds` takes them.
pub fn indexedFrontLayers(vertices: anytype, indices: []const u32) u8 {
    if (indices.len < 3 or indexedConvex(vertices, indices)) return 1;
    if ((indices.len / 3) * front_layer_directions > convex_checks_max) return 0;
    var most: u32 = 0;
    for (0..front_layer_directions) |n| {
        most = @max(most, frontLayersAlong(vertices, indices, fibonacciDirection(n, front_layer_directions)));
    }
    return @intCast(@min(most, std.math.maxInt(u8)));
}

/// The most front faces crossed by lines along `view` through a grid over
/// the part, a face counting where a line passes strictly inside it.
fn frontLayersAlong(vertices: anytype, indices: []const u32, view: Vec3) u32 {
    const helper: Vec3 = if (@abs(view.x) < 0.9) .{ .x = 1, .y = 0, .z = 0 } else .{ .x = 0, .y = 1, .z = 0 };
    const across = view.cross(helper).normalized();
    const up = view.cross(across);
    var low: [2]f32 = @splat(std.math.inf(f32));
    var high: [2]f32 = @splat(-std.math.inf(f32));
    for (indices) |index| {
        const position = vertices[index].position;
        for ([2]f32{ position.dot(across), position.dot(up) }, &low, &high) |along, *l, *h| {
            l.* = @min(l.*, along);
            h.* = @max(h.*, along);
        }
    }
    var cell: [2]f32 = undefined;
    for (&cell, low, high) |*size, l, h| size.* = @max(h - l, 1e-6) / front_layer_lines;
    var counts: [front_layer_lines][front_layer_lines]u16 = @splat(@splat(0));
    var most: u32 = 0;
    var i: usize = 0;
    while (i + 3 <= indices.len) : (i += 3) {
        var corners: [3][2]f32 = undefined;
        for (&corners, indices[i..][0..3]) |*corner, index| {
            const position = vertices[index].position;
            // Line `k` of the grid passes through `k`, the middle of its cell.
            corner.* = .{ (position.dot(across) - low[0]) / cell[0] - 0.5, (position.dot(up) - low[1]) / cell[1] - 0.5 };
        }
        const a = vertices[indices[i]].position;
        const out = vertices[indices[i + 1]].position.sub(a).cross(vertices[indices[i + 2]].position.sub(a));
        if (out.dot(view) >= 0) continue;
        const area = edgeSide(corners[0], corners[1], corners[2]);
        if (area == 0) continue;
        const first = gridRange(corners, 0);
        const second = gridRange(corners, 1);
        for (second.from..second.to) |y| {
            for (first.from..first.to) |x| {
                const point: [2]f32 = .{ @floatFromInt(x), @floatFromInt(y) };
                const inside = edgeSide(corners[0], corners[1], point) * area > 0 and
                    edgeSide(corners[1], corners[2], point) * area > 0 and
                    edgeSide(corners[2], corners[0], point) * area > 0;
                if (!inside) continue;
                counts[y][x] += 1;
                most = @max(most, counts[y][x]);
            }
        }
    }
    return most;
}

/// Twice the signed area of the triangle `a`, `b`, `point`. Worked out with
/// the edge's ends always in one order, so the two triangles sharing an edge
/// get exactly opposite values and a line on it counts for one at most.
fn edgeSide(a: [2]f32, b: [2]f32, point: [2]f32) f32 {
    const swapped = a[0] > b[0] or (a[0] == b[0] and a[1] > b[1]);
    const from = if (swapped) b else a;
    const to = if (swapped) a else b;
    const side = (to[0] - from[0]) * (point[1] - from[1]) - (to[1] - from[1]) * (point[0] - from[0]);
    return if (swapped) -side else side;
}

/// The grid lines along `axis` that `corners` may hold.
fn gridRange(corners: [3][2]f32, axis: usize) struct { from: usize, to: usize } {
    const low = @min(corners[0][axis], corners[1][axis], corners[2][axis]);
    const high = @max(corners[0][axis], corners[1][axis], corners[2][axis]);
    const last: f32 = front_layer_lines - 1;
    const from = std.math.clamp(@ceil(low), 0, last + 1);
    const to = std.math.clamp(@floor(high) + 1, 0, last + 1);
    return .{ .from = @intFromFloat(from), .to = @intFromFloat(@max(from, to)) };
}

/// Direction `n` of `count` spread evenly over the sphere.
fn fibonacciDirection(n: usize, count: usize) Vec3 {
    const golden_angle = std.math.pi * (3 - @sqrt(5.0));
    const z = 1 - (2 * @as(f32, @floatFromInt(n)) + 1) / @as(f32, @floatFromInt(count));
    const radius = @sqrt(@max(1 - z * z, 0));
    const angle = golden_angle * @as(f32, @floatFromInt(n));
    return .{ .x = radius * @cos(angle), .y = radius * @sin(angle), .z = z };
}

/// The smallest box holding the vertices `indices` names, turned with one
/// of its triangles' faces and edges or with the axes, as
/// `DrawList.Part.oriented_bounds` takes it; null for none. Exact for
/// boxes and panes turned any way. Past `convex_checks_max`, the axes'
/// box. Arguments as `indexedBounds` takes them.
pub fn indexedOrientedBounds(vertices: anytype, indices: []const u32) ?OrientedBox {
    const bounds = indexedBounds(vertices, indices) orelse return null;
    var best: OrientedBox = .ofAabb(bounds);
    if ((indices.len / 3) * indices.len > convex_checks_max) return best;
    var best_volume = volume(best);
    var i: usize = 0;
    while (i + 3 <= indices.len) : (i += 3) {
        const a = vertices[indices[i]].position;
        const edge = vertices[indices[i + 1]].position.sub(a);
        const out = edge.cross(vertices[indices[i + 2]].position.sub(a));
        if (out.length() <= 1e-12 or edge.length() <= 1e-6) continue;
        const normal = out.normalized();
        const along = edge.normalized();
        const candidate = fitBox(vertices, indices, .{ along, normal.cross(along), normal });
        const candidate_volume = volume(candidate);
        if (candidate_volume < best_volume) {
            best = candidate;
            best_volume = candidate_volume;
        }
    }
    return best;
}

/// The most sides `indexedFlatSides` finds: enough for blocks and prisms with
/// cut edges, and few enough to try every one for each ray.
pub const flat_sides_max = 16;

/// The sides of the triangles `indices` names, in `buffer`, when they close
/// a convex body with at most `flat_sides_max` of them, as
/// `DrawList.Part.flat_sides` takes them; none otherwise. Arguments as
/// `indexedBounds` takes them.
pub fn indexedFlatSides(vertices: anytype, indices: []const u32, buffer: *[flat_sides_max]FlatSide) []const FlatSide {
    const box = indexedBounds(vertices, indices) orelse return &.{};
    const tolerance = 1e-4 * box.max.sub(box.min).length();
    var count: usize = 0;
    // Of a closed body the triangles' areas, each along its normal, cancel out.
    var open: Vec3 = .zero;
    var whole_area: f32 = 0;
    var i: usize = 0;
    while (i + 3 <= indices.len) : (i += 3) {
        const a = vertices[indices[i]].position;
        const out = vertices[indices[i + 1]].position.sub(a).cross(vertices[indices[i + 2]].position.sub(a));
        const area = out.length();
        if (area <= 1e-12) continue;
        open = open.add(out);
        whole_area += area;
        const normal = out.scale(1 / area);
        const offset = a.dot(normal);
        for (buffer[0..count]) |side| {
            const same = normal.sub(.{ .x = side[0], .y = side[1], .z = side[2] }).length() < flat_side_turn_max and @abs(offset - side[3]) < tolerance;
            if (same) break;
        } else {
            if (count == flat_sides_max) return &.{};
            buffer[count] = .{ normal.x, normal.y, normal.z, offset };
            count += 1;
        }
    }
    if (count < 4 or open.length() > 1e-3 * whole_area or !indexedConvex(vertices, indices)) return &.{};
    return buffer[0..count];
}

/// How far apart, in radians, the normals of one flat side's triangles may be from rounding.
const flat_side_turn_max = 1e-3;

/// The box with unit `axes` holding the vertices `indices` names.
fn fitBox(vertices: anytype, indices: []const u32, axes: [3]Vec3) OrientedBox {
    var low: [3]f32 = @splat(std.math.inf(f32));
    var high: [3]f32 = @splat(-std.math.inf(f32));
    for (indices) |index| {
        const position = vertices[index].position;
        for (axes, &low, &high) |axis, *l, *h| {
            const along = position.dot(axis);
            l.* = @min(l.*, along);
            h.* = @max(h.*, along);
        }
    }
    var box: OrientedBox = .{ .center = .{ .x = 0, .y = 0, .z = 0 }, .half_axes = undefined };
    for (axes, low, high, &box.half_axes) |axis, l, h, *half| {
        box.center = box.center.add(axis.scale((l + h) / 2));
        half.* = axis.scale((h - l) / 2);
    }
    return box;
}

fn volume(box: OrientedBox) f32 {
    return box.half_axes[0].length() * box.half_axes[1].length() * box.half_axes[2].length();
}

/// Reorders the triangles `indices` names so that each piece, triangles
/// joined through corners at the same position (meshes split vertices along
/// seams), is one run, and returns each run's index count, in order. Draw
/// the pieces of a transparent part apart, so each is sorted and boxed on its
/// own. Arguments as `indexedBounds` takes them; the caller owns the result.
pub fn groupPieces(gpa: std.mem.Allocator, vertices: anytype, indices: []u32) error{OutOfMemory}![]u32 {
    const triangle_count: u32 = @intCast(indices.len / 3);
    const parents = try gpa.alloc(u32, triangle_count);
    defer gpa.free(parents);
    for (parents, 0..) |*parent, triangle| parent.* = @intCast(triangle);
    var corners: std.AutoHashMapUnmanaged([3]u32, u32) = .empty;
    defer corners.deinit(gpa);
    try corners.ensureTotalCapacity(gpa, triangle_count * 3);
    for (indices[0 .. triangle_count * 3], 0..) |index, corner| {
        const position = vertices[index].position;
        // Adding 0 turns -0 into 0, so both join.
        const key: [3]u32 = .{ @bitCast(position.x + 0), @bitCast(position.y + 0), @bitCast(position.z + 0) };
        const triangle: u32 = @intCast(corner / 3);
        const entry = corners.getOrPutAssumeCapacity(key);
        if (entry.found_existing) join(parents, entry.value_ptr.*, triangle) else entry.value_ptr.* = triangle;
    }

    const none = std.math.maxInt(u32);
    const root_pieces = try gpa.alloc(u32, triangle_count);
    defer gpa.free(root_pieces);
    @memset(root_pieces, none);
    const triangle_pieces = try gpa.alloc(u32, triangle_count);
    defer gpa.free(triangle_pieces);
    var counts: std.ArrayList(u32) = .empty;
    errdefer counts.deinit(gpa);
    for (triangle_pieces, 0..) |*piece, triangle| {
        const root = find(parents, @intCast(triangle));
        if (root_pieces[root] == none) {
            root_pieces[root] = @intCast(counts.items.len);
            try counts.append(gpa, 0);
        }
        piece.* = root_pieces[root];
        counts.items[piece.*] += 3;
    }

    const starts = root_pieces[0..counts.items.len];
    var start: u32 = 0;
    for (starts, counts.items) |*piece_start, count| {
        piece_start.* = start;
        start += count;
    }
    const before = try gpa.dupe(u32, indices[0 .. triangle_count * 3]);
    defer gpa.free(before);
    for (triangle_pieces, 0..) |piece, triangle| {
        indices[starts[piece]..][0..3].* = before[triangle * 3 ..][0..3].*;
        starts[piece] += 3;
    }
    return counts.toOwnedSlice(gpa);
}

/// The triangle standing for `triangle`'s piece in `parents`.
fn find(parents: []u32, triangle: u32) u32 {
    var at = triangle;
    while (parents[at] != at) {
        parents[at] = parents[parents[at]];
        at = parents[at];
    }
    return at;
}

fn join(parents: []u32, a: u32, b: u32) void {
    const root_a = find(parents, a);
    const root_b = find(parents, b);
    parents[@max(root_a, root_b)] = @min(root_a, root_b);
}

comptime {
    std.debug.assert(@sizeOf(Vertex) == 64);
    std.debug.assert(@offsetOf(Vertex, "normal") == 16 and @offsetOf(Vertex, "uv") == 32 and @offsetOf(Vertex, "lightmap_uv") == 40);
    std.debug.assert(@sizeOf(SkinWeights) == 16);
}

test "rgb puts red first" {
    try std.testing.expectEqual([4]u8{ 0x12, 0x34, 0x56, 0xff }, rgb(0x123456));
}

test "indexed bounds hold only the vertices named" {
    const at = struct {
        fn vertex(x: f32, y: f32, z: f32) Vertex {
            return .{ .position = .{ .x = x, .y = y, .z = z }, .color = .{ 255, 255, 255, 255 }, .normal = .{ .x = 0, .y = 1, .z = 0 } };
        }
    };
    const vertices = [_]Vertex{ at.vertex(1, 2, 3), at.vertex(-1, 5, 0), at.vertex(100, 100, 100), at.vertex(0, 0, -2) };
    const box = indexedBounds(&vertices, &.{ 0, 1, 3, 1 }).?;
    try std.testing.expectEqual(Vec3{ .x = -1, .y = 0, .z = -2 }, box.min);
    try std.testing.expectEqual(Vec3{ .x = 1, .y = 5, .z = 3 }, box.max);
    try std.testing.expectEqual(null, indexedBounds(&vertices, &.{}));
}

test "a closed box and a flat pane are convex, a bowl is not" {
    const at = struct {
        fn vertex(x: f32, y: f32, z: f32) Vertex {
            return .{ .position = .{ .x = x, .y = y, .z = z }, .color = .{ 255, 255, 255, 255 }, .normal = .{ .x = 0, .y = 1, .z = 0 } };
        }
    };
    var corners: [8]Vertex = undefined;
    for (&corners, 0..) |*corner, i| {
        corner.* = at.vertex(if (i & 1 == 0) -1 else 1, if (i & 2 == 0) -1 else 1, if (i & 4 == 0) -1 else 1);
    }
    // Each face wound so its front is outside.
    const box = [_]u32{
        0, 2, 1, 1, 2, 3, // -z
        4, 5, 6, 5, 7, 6, // +z
        0, 1, 4, 1, 5, 4, // -y
        2, 6, 3, 3, 6, 7, // +y
        0, 4, 2, 2, 4, 6, // -x
        1, 3, 5, 3, 7, 5, // +x
    };
    try std.testing.expect(indexedConvex(&corners, &box));
    try std.testing.expect(indexedConvex(&corners, box[0..6]));
    // Its inside, seen from within: the far wall shows behind the near one.
    var inside: [box.len]u32 = undefined;
    for (0..box.len / 3) |t| inside[t * 3 ..][0..3].* = .{ box[t * 3], box[t * 3 + 2], box[t * 3 + 1] };
    try std.testing.expect(!indexedConvex(&corners, &inside));
    // Two faces of an open box, fronts inward: a bowl.
    try std.testing.expect(!indexedConvex(&corners, inside[0..12]));
}

test "front layers: one for a box, its inside, or a pane; two for panes in a row, two or three for a torus; flat sides only of the box" {
    const at = struct {
        fn vertex(x: f32, y: f32, z: f32) Vertex {
            return .{ .position = .{ .x = x, .y = y, .z = z }, .color = .{ 255, 255, 255, 255 }, .normal = .{ .x = 0, .y = 1, .z = 0 } };
        }
    };
    var corners: [8]Vertex = undefined;
    for (&corners, 0..) |*corner, i| {
        corner.* = at.vertex(if (i & 1 == 0) -1 else 1, if (i & 2 == 0) -1 else 1, if (i & 4 == 0) -1 else 1);
    }
    const box = [_]u32{ 0, 2, 1, 1, 2, 3, 4, 5, 6, 5, 7, 6, 0, 1, 4, 1, 5, 4, 2, 6, 3, 3, 6, 7, 0, 4, 2, 2, 4, 6, 1, 3, 5, 3, 7, 5 };
    try std.testing.expectEqual(1, indexedFrontLayers(&corners, &box));
    var inside: [box.len]u32 = undefined;
    for (0..box.len / 3) |t| inside[t * 3 ..][0..3].* = .{ box[t * 3], box[t * 3 + 2], box[t * 3 + 1] };
    try std.testing.expectEqual(1, indexedFrontLayers(&corners, &inside));
    var buffer: [flat_sides_max]FlatSide = undefined;
    const sides = indexedFlatSides(&corners, &box, &buffer);
    try std.testing.expectEqual(6, sides.len);
    for (sides) |side| try std.testing.expectApproxEqAbs(1, side[3], 1e-5);
    // Turned inward, or with a side missing, it holds nothing in.
    try std.testing.expectEqual(0, indexedFlatSides(&corners, &inside, &buffer).len);
    try std.testing.expectEqual(0, indexedFlatSides(&corners, box[0..30], &buffer).len);
    // The box's -z face and a copy of its +z face turned to face -z too.
    const in_a_row = [_]u32{ 0, 2, 1, 1, 2, 3, 4, 6, 5, 5, 6, 7 };
    try std.testing.expectEqual(2, indexedFrontLayers(&corners, &in_a_row));

    const around = 48;
    const tube = 24;
    var ring: [around * tube]Vertex = undefined;
    for (0..around) |u| for (0..tube) |v| {
        const theta = 2 * std.math.pi * @as(f32, @floatFromInt(u)) / around;
        const phi = 2 * std.math.pi * @as(f32, @floatFromInt(v)) / tube;
        const reach = 1 + 0.4 * @cos(phi);
        ring[u * tube + v] = at.vertex(reach * @cos(theta), reach * @sin(theta), 0.4 * @sin(phi));
    };
    var torus: [around * tube * 6]u32 = undefined;
    for (0..around) |u| for (0..tube) |v| {
        const here: u32 = @intCast(u * tube + v);
        const next_u: u32 = @intCast(((u + 1) % around) * tube + v);
        const next_v: u32 = @intCast(u * tube + (v + 1) % tube);
        const both: u32 = @intCast(((u + 1) % around) * tube + (v + 1) % tube);
        torus[(u * tube + v) * 6 ..][0..6].* = .{ here, next_u, both, here, both, next_v };
    };
    // A smooth torus is entered twice at most; its facets fold near its outline, so a line may enter a third time.
    const torus_layers = indexedFrontLayers(&ring, &torus);
    try std.testing.expect(torus_layers == 2 or torus_layers == 3);
    try std.testing.expectEqual(0, indexedFlatSides(&ring, &torus, &buffer).len);
}

test "pieces apart are grouped into runs, and seams and -0 do not split one" {
    const at = struct {
        fn vertex(x: f32, y: f32, z: f32) Vertex {
            return .{ .position = .{ .x = x, .y = y, .z = z }, .color = .{ 255, 255, 255, 255 }, .normal = .{ .x = 0, .y = 1, .z = 0 } };
        }
    };
    const vertices = [_]Vertex{
        // A quad at z = 0, its second triangle on vertices of its own as across a seam.
        at.vertex(0, 0, 0),    at.vertex(1, 0, 0), at.vertex(0, 1, 0),
        at.vertex(1, 0, -0.0), at.vertex(1, 1, 0), at.vertex(0, 1, 0),
        // A triangle 5 m away.
        at.vertex(0, 0, 5),    at.vertex(1, 0, 5), at.vertex(0, 1, 5),
    };
    var indices = [_]u32{ 0, 1, 2, 6, 7, 8, 3, 4, 5 };
    const counts = try groupPieces(std.testing.allocator, &vertices, &indices);
    defer std.testing.allocator.free(counts);
    try std.testing.expectEqualSlices(u32, &.{ 6, 3 }, counts);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 }, &indices);

    const none = try groupPieces(std.testing.allocator, &vertices, &.{});
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(0, none.len);
}

test "a pane turned about its up axis gets a box as thin as it, not its axes' box" {
    const at = struct {
        fn vertex(x: f32, y: f32, z: f32) Vertex {
            return .{ .position = .{ .x = x, .y = y, .z = z }, .color = .{ 255, 255, 255, 255 }, .normal = .{ .x = 0, .y = 1, .z = 0 } };
        }
    };
    // A 2 m by 1 m pane 0.1 m thick, turned 45 deg: its corners at +/-1 along (1, 0, 1) / sqrt(2), +/-0.05 along (1, 0, -1) / sqrt(2).
    const s = std.math.sqrt1_2;
    var corners: [8]Vertex = undefined;
    for (&corners, 0..) |*corner, i| {
        const wide: f32 = if (i & 1 == 0) -1 else 1;
        const thick: f32 = if (i & 4 == 0) -0.05 else 0.05;
        corner.* = at.vertex(s * (wide + thick), if (i & 2 == 0) 0 else 1, s * (wide - thick));
    }
    const box = [_]u32{ 0, 2, 1, 1, 2, 3, 4, 5, 6, 5, 7, 6, 0, 1, 4, 1, 5, 4, 2, 6, 3, 3, 6, 7, 0, 4, 2, 2, 4, 6, 1, 3, 5, 3, 7, 5 };
    const fitted = indexedOrientedBounds(&corners, &box).?;
    var halves: [3]f32 = undefined;
    for (fitted.half_axes, &halves) |axis, *half| half.* = axis.length();
    std.mem.sort(f32, &halves, {}, std.sort.asc(f32));
    try std.testing.expectApproxEqAbs(0.05, halves[0], 1e-5);
    try std.testing.expectApproxEqAbs(0.5, halves[1], 1e-5);
    try std.testing.expectApproxEqAbs(1, halves[2], 1e-5);
    try std.testing.expectApproxEqAbs(0, fitted.center.sub(.{ .x = 0, .y = 0.5, .z = 0 }).length(), 1e-5);
    try std.testing.expectEqual(null, indexedOrientedBounds(&corners, &.{}));
}
