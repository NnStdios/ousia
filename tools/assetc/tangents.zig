//! Tangents for meshes exported without them, the way
//! `format.Vertex.tangent` holds them: Blender's own come from MikkTSpace
//! and match baked normal maps exactly, so these are only the fallback.

const std = @import("std");
const core = @import("core");
const Vec3 = core.math.Vec3;

/// Fills in `vertices`' tangents from the triangles in `indices`, averaged
/// at shared vertices. A vertex whose triangles have no usable UVs gets
/// any direction along its surface.
pub fn compute(comptime Vertex: type, allocator: std.mem.Allocator, vertices: []Vertex, indices: []const u32) error{OutOfMemory}!void {
    const along_u = try allocator.alloc(Vec3, vertices.len);
    defer allocator.free(along_u);
    const up_image = try allocator.alloc(Vec3, vertices.len);
    defer allocator.free(up_image);
    @memset(along_u, .zero);
    @memset(up_image, .zero);

    for (std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(indices))) |triangle| {
        const a = vertices[triangle[0]];
        const b = vertices[triangle[1]];
        const c = vertices[triangle[2]];
        const edge_b = b.position.sub(a.position);
        const edge_c = c.position.sub(a.position);
        const u_b = b.uv.x - a.uv.x;
        const v_b = b.uv.y - a.uv.y;
        const u_c = c.uv.x - a.uv.x;
        const v_c = c.uv.y - a.uv.y;
        const area = u_b * v_c - u_c * v_b;
        if (area == 0) continue;
        const s = edge_b.scale(v_c).sub(edge_c.scale(v_b)).scale(1 / area);
        // V runs down the image, so the bitangent is its opposite.
        const t = edge_b.scale(u_c).sub(edge_c.scale(u_b)).scale(1 / area);
        for (triangle) |index| {
            along_u[index] = along_u[index].add(s);
            up_image[index] = up_image[index].add(t);
        }
    }

    for (vertices, along_u, up_image) |*vertex, s, t| {
        const normal = vertex.normal;
        const flat = s.sub(normal.scale(normal.dot(s)));
        const tangent = if (flat.lengthSq() > 1e-12) flat.normalized() else anyPerpendicular(normal);
        const handedness: f32 = if (normal.cross(tangent).dot(t) < 0) -1 else 1;
        vertex.tangent = .{ tangent.x, tangent.y, tangent.z, handedness };
    }
}

fn anyPerpendicular(normal: Vec3) Vec3 {
    const axis: Vec3 = if (@abs(normal.x) < 0.9) .{ .x = 1, .y = 0, .z = 0 } else .{ .x = 0, .y = 1, .z = 0 };
    return axis.sub(normal.scale(normal.dot(axis))).normalized();
}

const testing = std.testing;
const Vec2 = core.math.Vec2;
const TestVertex = struct { position: Vec3, normal: Vec3, uv: Vec2, tangent: [4]f32 = undefined };

test "tangents follow +U and the bitangent goes up the image" {
    const up: Vec3 = .{ .x = 0, .y = 0, .z = -1 };
    var vertices = [_]TestVertex{
        .{ .position = .{ .x = 0, .y = 0, .z = 0 }, .normal = up, .uv = .{ .x = 0, .y = 1 } },
        .{ .position = .{ .x = 1, .y = 0, .z = 0 }, .normal = up, .uv = .{ .x = 1, .y = 1 } },
        .{ .position = .{ .x = 0, .y = 1, .z = 0 }, .normal = up, .uv = .{ .x = 0, .y = 0 } },
    };
    try compute(TestVertex, testing.allocator, &vertices, &.{ 0, 1, 2 });
    for (vertices) |vertex| {
        const tangent: Vec3 = .{ .x = vertex.tangent[0], .y = vertex.tangent[1], .z = vertex.tangent[2] };
        try testing.expectEqual(Vec3{ .x = 1, .y = 0, .z = 0 }, tangent);
        const bitangent = up.cross(tangent).scale(vertex.tangent[3]);
        try testing.expectEqual(1, bitangent.y);
    }
}

test "mirrored UVs flip the handedness" {
    const up: Vec3 = .{ .x = 0, .y = 0, .z = -1 };
    var vertices = [_]TestVertex{
        .{ .position = .{ .x = 0, .y = 0, .z = 0 }, .normal = up, .uv = .{ .x = 0, .y = 0 } },
        .{ .position = .{ .x = 1, .y = 0, .z = 0 }, .normal = up, .uv = .{ .x = 1, .y = 0 } },
        .{ .position = .{ .x = 0, .y = 1, .z = 0 }, .normal = up, .uv = .{ .x = 0, .y = 1 } },
    };
    try compute(TestVertex, testing.allocator, &vertices, &.{ 0, 1, 2 });
    const tangent: Vec3 = .{ .x = 1, .y = 0, .z = 0 };
    try testing.expectEqual(tangent, Vec3{ .x = vertices[0].tangent[0], .y = vertices[0].tangent[1], .z = vertices[0].tangent[2] });
    try testing.expectEqual(-1, up.cross(tangent).scale(vertices[0].tangent[3]).y);
}

test "a triangle with no UVs still gets a unit tangent along its surface" {
    const up: Vec3 = .{ .x = 0, .y = 1, .z = 0 };
    var vertices = [_]TestVertex{
        .{ .position = .{ .x = 0, .y = 0, .z = 0 }, .normal = up, .uv = .zero },
        .{ .position = .{ .x = 1, .y = 0, .z = 0 }, .normal = up, .uv = .zero },
        .{ .position = .{ .x = 0, .y = 0, .z = 1 }, .normal = up, .uv = .zero },
    };
    try compute(TestVertex, testing.allocator, &vertices, &.{ 0, 1, 2 });
    const tangent: Vec3 = .{ .x = vertices[0].tangent[0], .y = vertices[0].tangent[1], .z = vertices[0].tangent[2] };
    try testing.expectApproxEqAbs(1, tangent.length(), 1e-6);
    try testing.expectApproxEqAbs(0, tangent.dot(up), 1e-6);
}
