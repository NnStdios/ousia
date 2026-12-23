//! What a mesh takes up wherever it is placed and however it is posed.

const std = @import("std");
const core = @import("core");
const Mesh = @import("Mesh.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;

/// Owns `joints`; free with `free`.
pub const MeshBounds = @This();

/// Around the vertices a joint moves, in mesh space.
const Sphere = struct {
    center: Vec3,
    /// Negative for a joint moving none.
    radius: f32,
};

/// In mesh space, unposed.
box: Aabb,
/// Per joint; empty for a mesh without skin weights.
joints: []const Sphere = &.{},

/// Those of `vertices`, moved by `skin` (one each, or none at all).
pub fn init(gpa: std.mem.Allocator, vertices: []const Mesh.Vertex, skin: []const Mesh.SkinWeights) std.mem.Allocator.Error!MeshBounds {
    var box = pointBox(vertices[0].position);
    for (vertices[1..]) |vertex| box = box.merged(pointBox(vertex.position));
    return .{ .box = box, .joints = if (skin.len == 0) &.{} else try jointSpheres(gpa, vertices, skin) };
}

/// Not `deinit`, which `zpool` would call without the allocator.
pub fn free(bounds: MeshBounds, gpa: std.mem.Allocator) void {
    gpa.free(bounds.joints);
}

/// The world-space box of the mesh moved by `transform`, unposed.
pub fn placed(bounds: MeshBounds, transform: Mat4) Aabb {
    const half = bounds.box.max.sub(bounds.box.min).scale(0.5);
    const m = transform.m;
    return .fromCenterHalf(transform.transformPoint(bounds.box.min.add(half)), .{
        .x = half.x * @abs(m[0]) + half.y * @abs(m[4]) + half.z * @abs(m[8]),
        .y = half.x * @abs(m[1]) + half.y * @abs(m[5]) + half.z * @abs(m[9]),
        .z = half.x * @abs(m[2]) + half.y * @abs(m[6]) + half.z * @abs(m[10]),
    });
}

/// A world-space box holding the mesh posed by `joints` (as
/// `DrawList.drawSkinned` takes them), then moved by `transform`.
pub fn posed(bounds: MeshBounds, transform: Mat4, joints: []const Mat4) Aabb {
    // A vertex is a weighted mean of where its joints put it, and each puts
    // it inside its sphere, so a box around the spheres holds every vertex.
    var result: ?Aabb = null;
    const count = @min(bounds.joints.len, joints.len);
    for (bounds.joints[0..count], joints[0..count]) |sphere, joint| {
        if (sphere.radius < 0) continue;
        const matrix = joint.mul(transform);
        const m = matrix.m;
        const box: Aabb = .fromCenterHalf(matrix.transformPoint(sphere.center), .{
            .x = sphere.radius * Vec3.length(.{ .x = m[0], .y = m[4], .z = m[8] }),
            .y = sphere.radius * Vec3.length(.{ .x = m[1], .y = m[5], .z = m[9] }),
            .z = sphere.radius * Vec3.length(.{ .x = m[2], .y = m[6], .z = m[10] }),
        });
        result = if (result) |all| all.merged(box) else box;
    }
    return result orelse bounds.placed(transform);
}

fn jointSpheres(gpa: std.mem.Allocator, vertices: []const Mesh.Vertex, skin: []const Mesh.SkinWeights) std.mem.Allocator.Error![]const Sphere {
    var count: usize = 0;
    for (skin) |weights| {
        for (weights.joints, weights.weights) |joint, weight| {
            if (weight > 0) count = @max(count, @as(usize, joint) + 1);
        }
    }
    const boxes = try gpa.alloc(?Aabb, count);
    defer gpa.free(boxes);
    @memset(boxes, null);
    for (vertices, skin) |vertex, weights| {
        for (weights.joints, weights.weights) |joint, weight| {
            if (weight == 0) continue;
            const point = pointBox(vertex.position);
            boxes[joint] = if (boxes[joint]) |box| box.merged(point) else point;
        }
    }
    const spheres = try gpa.alloc(Sphere, count);
    for (spheres, boxes) |*sphere, box| {
        sphere.* = if (box) |b| .{ .center = b.min.add(b.max).scale(0.5), .radius = 0 } else .{ .center = .zero, .radius = -1 };
    }
    for (vertices, skin) |vertex, weights| {
        for (weights.joints, weights.weights) |joint, weight| {
            if (weight == 0) continue;
            const sphere = &spheres[joint];
            sphere.radius = @max(sphere.radius, vertex.position.sub(sphere.center).length());
        }
    }
    return spheres;
}

fn pointBox(point: Vec3) Aabb {
    return .{ .min = point, .max = point };
}

const testing = std.testing;

fn testVertex(x: f32, y: f32, z: f32) Mesh.Vertex {
    return .{ .position = .{ .x = x, .y = y, .z = z }, .color = Mesh.rgb(0), .normal = .{ .x = 0, .y = 1, .z = 0 } };
}

fn expectHolds(box: Aabb, point: Vec3) !void {
    const slack = 1e-4;
    try testing.expect(box.min.x <= point.x + slack and box.min.y <= point.y + slack and box.min.z <= point.z + slack);
    try testing.expect(box.max.x >= point.x - slack and box.max.y >= point.y - slack and box.max.z >= point.z - slack);
}

test "a bent arm stays inside its joints' spheres" {
    // Along +Y: joint 0 moves the lower half, joint 2 the upper, both the elbow; joint 1 nothing.
    var vertices: [9]Mesh.Vertex = undefined;
    var skin: [9]Mesh.SkinWeights = undefined;
    for (&vertices, &skin, 0..) |*vertex, *weights, i| {
        const y: f32 = @floatFromInt(i);
        vertex.* = testVertex(if (i % 2 == 0) 0.3 else -0.3, y, 0.2);
        const upper: u16 = if (i < 4) 0 else if (i == 4) 30000 else 65535;
        weights.* = .{ .joints = .{ 0, 2, 0, 0 }, .weights = .{ 65535 - upper, upper, 0, 0 } };
    }
    const bounds: MeshBounds = try .init(testing.allocator, &vertices, &skin);
    defer bounds.free(testing.allocator);
    try testing.expectEqual(3, bounds.joints.len);
    try testing.expect(bounds.joints[1].radius < 0);

    const bend = Mat4.fromQuat(.fromAxisAngle(.{ .x = 0, .y = 0, .z = 1 }, 2.1));
    const elbow: Vec3 = .{ .x = 0, .y = 4, .z = 0 };
    const joints = [_]Mat4{ .identity, .identity, Mat4.fromTranslation(elbow.neg()).mul(bend).mul(.fromTranslation(elbow)) };
    const transform = Mat4.fromScale(.{ .x = 2, .y = 2, .z = 2 }).mul(.fromTranslation(.{ .x = 10, .y = -1, .z = 3 }));
    const box = bounds.posed(transform, &joints);
    for (vertices, skin) |vertex, weights| {
        const upper = @as(f32, @floatFromInt(weights.weights[1])) / 65535;
        const lower_at = joints[0].transformPoint(vertex.position);
        const upper_at = joints[2].transformPoint(vertex.position);
        const point = transform.transformPoint(lower_at.scale(1 - upper).add(upper_at.scale(upper)));
        try expectHolds(box, point);
    }
}

test "a placed box holds the turned mesh" {
    const vertices = [_]Mesh.Vertex{ testVertex(-1, 0, 0), testVertex(2, 1, 0.5), testVertex(0, -3, 4) };
    const bounds: MeshBounds = try .init(testing.allocator, &vertices, &.{});
    defer bounds.free(testing.allocator);
    const transform = Mat4.fromQuat(.fromAxisAngle(Vec3.normalized(.{ .x = 1, .y = 2, .z = -1 }), 0.9)).mul(.fromTranslation(.{ .x = 5, .y = 0, .z = -2 }));
    const box = bounds.placed(transform);
    for (vertices) |vertex| try expectHolds(box, transform.transformPoint(vertex.position));
}
