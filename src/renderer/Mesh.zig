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
