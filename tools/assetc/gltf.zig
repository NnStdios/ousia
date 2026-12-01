//! What the glTF importers share: parsing, reading accessors, and the
//! reflection from glTF's frame into ours.
//!
//! glTF is right-handed with +Y up and the asset front at +Z; our world is
//! left-handed with the same up and front. A rotation cannot change
//! handedness, so import reflects through the YZ plane: X is negated on
//! points and directions, quaternions `(x, y, z, w)` become `(x, -y, -z, w)`,
//! matrices `M` become `S * M * S` with `S = diag(-1, 1, 1)`, and triangles
//! reverse their winding.

const std = @import("std");
const core = @import("core");
const zmesh = @import("zmesh");
pub const cgltf = zmesh.io.zcgltf;
const meshopt = zmesh.opt;
const Vec3 = core.math.Vec3;
const Quat = core.math.Quat;
const Mat4 = core.math.Mat4;

/// Every failure first writes a line naming the cause to the diagnostics writer.
pub const Error = error{ OutOfMemory, InvalidGltf, Unsupported, WriteFailed };

/// meshoptimizer's recommended overdraw threshold: up to 5% worse vertex
/// cache efficiency for less overdraw.
const overdraw_threshold = 1.05;

/// Parses and validates the glTF at `path`, whose external buffers are
/// found beside it. Free the result with `cgltf.free`.
pub fn parseFile(path: [:0]const u8, diagnostics: *std.Io.Writer) Error!*cgltf.Data {
    const options: cgltf.Options = .{};
    const data = cgltf.parseFile(options, path) catch |err| return fail(diagnostics, "{s}: cannot parse: {t}", .{ path, err });
    errdefer cgltf.free(data);
    cgltf.loadBuffers(options, data, path) catch |err| return fail(diagnostics, "{s}: cannot load buffers: {t}", .{ path, err });
    try validate(data, diagnostics);
    return data;
}

/// Like `parseFile`, for a glTF or GLB held in memory whose buffers are
/// embedded (GLB chunk or `data:` URIs).
pub fn parseBytes(bytes: []const u8, diagnostics: *std.Io.Writer) Error!*cgltf.Data {
    const options: cgltf.Options = .{};
    const data = cgltf.parse(options, bytes) catch |err| return fail(diagnostics, "cannot parse: {t}", .{err});
    errdefer cgltf.free(data);
    cgltf.loadBuffers(options, data, "") catch |err| return fail(diagnostics, "cannot load buffers: {t}", .{err});
    try validate(data, diagnostics);
    return data;
}

fn validate(data: *cgltf.Data, diagnostics: *std.Io.Writer) Error!void {
    const validity = cgltf.validate(data);
    if (validity != .success) return fail(diagnostics, "the glTF is invalid: {t}", .{validity});
    for (slice(cgltf.BufferView, data.buffer_views, data.buffer_views_count)) |view| {
        if (view.has_meshopt_compression != 0) {
            return unsupported(diagnostics, "meshopt compression is not supported; export uncompressed", .{});
        }
    }
}

pub fn fail(diagnostics: *std.Io.Writer, comptime fmt: []const u8, args: anytype) Error {
    try diagnostics.print(fmt ++ "\n", args);
    return error.InvalidGltf;
}

pub fn unsupported(diagnostics: *std.Io.Writer, comptime fmt: []const u8, args: anytype) Error {
    try diagnostics.print(fmt ++ "\n", args);
    return error.Unsupported;
}

/// Refuses primitives the importers cannot read and warns about dropped
/// morph targets.
pub fn checkPrimitive(mesh_name: []const u8, primitive: *const cgltf.Primitive, diagnostics: *std.Io.Writer) Error!void {
    if (primitive.type != .triangles) {
        return unsupported(diagnostics, "mesh '{s}': {t} primitives are not supported, only triangles", .{ mesh_name, primitive.type });
    }
    if (primitive.has_draco_mesh_compression != 0) {
        return unsupported(diagnostics, "mesh '{s}': Draco compression is not supported; export uncompressed", .{mesh_name});
    }
    if (primitive.targets_count != 0) {
        try diagnostics.print("mesh '{s}': morph targets are not supported and were dropped\n", .{mesh_name});
    }
}

/// The attributes a primitive uses; any others are ignored.
pub const Attributes = struct {
    position: *cgltf.Accessor,
    normal: *cgltf.Accessor,
    uv: ?*cgltf.Accessor = null,
    /// The second UV set, which maps use for lightmaps.
    uv2: ?*cgltf.Accessor = null,
    color: ?*cgltf.Accessor = null,
    tangent: ?*cgltf.Accessor = null,
    joints: ?*cgltf.Accessor = null,
    weights: ?*cgltf.Accessor = null,

    /// Finds the attributes, refusing a primitive without positions, normals
    /// of the same count, or colours of another shape than RGB or RGBA.
    pub fn find(mesh_name: []const u8, primitive: *const cgltf.Primitive, diagnostics: *std.Io.Writer) Error!Attributes {
        var position: ?*cgltf.Accessor = null;
        var normal: ?*cgltf.Accessor = null;
        var uv: ?*cgltf.Accessor = null;
        var uv2: ?*cgltf.Accessor = null;
        var color: ?*cgltf.Accessor = null;
        var tangent: ?*cgltf.Accessor = null;
        var joints: ?*cgltf.Accessor = null;
        var weights: ?*cgltf.Accessor = null;
        for (primitive.attributes[0..primitive.attributes_count]) |attribute| {
            const first_set = attribute.index == 0;
            switch (attribute.type) {
                .position => position = attribute.data,
                .normal => normal = attribute.data,
                .tangent => tangent = attribute.data,
                .texcoord => switch (attribute.index) {
                    0 => uv = attribute.data,
                    1 => uv2 = attribute.data,
                    else => {},
                },
                .color => if (first_set) {
                    color = attribute.data;
                },
                .joints => if (first_set) {
                    joints = attribute.data;
                },
                .weights => if (first_set) {
                    weights = attribute.data;
                },
                else => {},
            }
        }
        const found: Attributes = .{
            .position = position orelse return fail(diagnostics, "mesh '{s}': a primitive has no positions", .{mesh_name}),
            .normal = normal orelse return unsupported(diagnostics, "mesh '{s}': a primitive has no normals; export with normals", .{mesh_name}),
            .uv = uv,
            .uv2 = uv2,
            .color = color,
            .tangent = tangent,
            .joints = joints,
            .weights = weights,
        };
        if (found.normal.count != found.position.count) return fail(diagnostics, "mesh '{s}': normal and position counts differ", .{mesh_name});
        if (found.color) |colors| {
            if (colors.type != .vec3 and colors.type != .vec4) return fail(diagnostics, "mesh '{s}': colours must be RGB or RGBA", .{mesh_name});
            if (colors.count != found.position.count) return fail(diagnostics, "mesh '{s}': colour and position counts differ", .{mesh_name});
        }
        return found;
    }

    /// The vertex's linear RGBA colour, opaque white without `COLOR_0`.
    pub fn readColor(attributes: Attributes, i: usize) [4]f32 {
        var rgba: [4]f32 = @splat(1);
        const accessor = attributes.color orelse return rgba;
        _ = accessor.readFloat(i, rgba[0..accessor.type.numComponents()]);
        return rgba;
    }

    /// Vertex `i`'s tangent in our frame, or null when the mesh has none.
    pub fn readTangent(attributes: Attributes, i: usize) ?[4]f32 {
        const accessor = attributes.tangent orelse return null;
        var tangent: [4]f32 = undefined;
        _ = accessor.readFloat(i, &tangent);
        return reflectTangent(tangent);
    }
};

/// Reflecting flips the sign `cross(normal, tangent)` needs to stay the same bitangent.
fn reflectTangent(tangent: [4]f32) [4]f32 {
    const reflected = reflectPoint(tangent[0..3].*);
    return .{ reflected.x, reflected.y, reflected.z, -tangent[3] };
}

/// A linear RGBA colour as sRGB-encoded bytes; alpha stays linear.
pub fn colorBytes(color: [4]f32) [4]u8 {
    return .{ srgbByte(color[0]), srgbByte(color[1]), srgbByte(color[2]), unormByte(color[3]) };
}

fn srgbByte(linear: f32) u8 {
    const clamped = std.math.clamp(linear, 0, 1);
    const encoded = if (clamped <= 0.0031308) clamped * 12.92 else 1.055 * std.math.pow(f32, clamped, 1.0 / 2.4) - 0.055;
    return unormByte(encoded);
}

fn unormByte(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

/// Reads the primitive's indices (or 0, 1, 2, ... when it has none) and
/// checks them. The caller owns the result.
pub fn readIndices(allocator: std.mem.Allocator, mesh_name: []const u8, primitive: *const cgltf.Primitive, vertex_count: usize, diagnostics: *std.Io.Writer) Error![]u32 {
    const index_count = if (primitive.indices) |a| a.count else vertex_count;
    if (index_count % 3 != 0) return fail(diagnostics, "mesh '{s}': index count {d} is not a multiple of 3", .{ mesh_name, index_count });
    const indices = try allocator.alloc(u32, index_count);
    errdefer allocator.free(indices);
    if (primitive.indices) |a| {
        _ = a.unpackIndices(indices);
    } else {
        for (indices, 0..) |*index, i| index.* = @intCast(i);
    }
    for (indices) |index| {
        if (index >= vertex_count) return fail(diagnostics, "mesh '{s}': index {d} is past the last vertex", .{ mesh_name, index });
    }
    return indices;
}

/// Swaps two corners of every triangle.
pub fn reverseWinding(indices: []u32) void {
    var triangle: usize = 0;
    while (triangle < indices.len) : (triangle += 3) {
        std.mem.swap(u32, &indices[triangle + 1], &indices[triangle + 2]);
    }
}

/// A mesh after `optimize`; free with `deinit`.
pub fn Optimized(comptime Vertex: type) type {
    return struct {
        vertices: []Vertex,
        indices: []u32,

        pub fn deinit(mesh: @This(), allocator: std.mem.Allocator) void {
            allocator.free(mesh.vertices);
            allocator.free(mesh.indices);
        }
    };
}

/// Drops duplicate vertices, then orders triangles for the vertex cache
/// and less overdraw, and vertices for fetch locality. `Vertex` must start
/// with its position as three `f32`s.
pub fn optimize(comptime Vertex: type, allocator: std.mem.Allocator, vertices: []const Vertex, indices: []const u32) error{OutOfMemory}!Optimized(Vertex) {
    const remap = try allocator.alloc(u32, vertices.len);
    defer allocator.free(remap);
    const unique_count = meshopt.generateVertexRemap(remap, indices, Vertex, vertices);

    const unique = try allocator.alloc(Vertex, unique_count);
    defer allocator.free(unique);
    meshopt.remapVertexBuffer(Vertex, unique, vertices, remap);
    const final_indices = try allocator.alloc(u32, indices.len);
    errdefer allocator.free(final_indices);
    meshopt.remapIndexBuffer(final_indices, indices, remap);

    const cache_ordered = try allocator.alloc(u32, indices.len);
    defer allocator.free(cache_ordered);
    meshopt.optimizeVertexCache(cache_ordered, final_indices, unique_count);
    meshopt.optimizeOverdraw(final_indices, cache_ordered, Vertex, unique, overdraw_threshold);

    const final_vertices = try allocator.alloc(Vertex, unique_count);
    const vertex_count = meshopt.optimizeVertexFetch(Vertex, final_vertices, final_indices, unique);
    std.debug.assert(vertex_count == unique_count);
    return .{ .vertices = final_vertices, .indices = final_indices };
}

/// Merges vertices at the same position and points `triangles` at the
/// survivors. The caller owns the result.
pub fn weld(allocator: std.mem.Allocator, positions: []const Vec3, triangles: [][3]u32) error{OutOfMemory}![]Vec3 {
    const indices = std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(triangles));
    const remap = try allocator.alloc(u32, positions.len);
    defer allocator.free(remap);
    const unique_count = meshopt.generateVertexRemap(remap, indices, Vec3, positions);
    const unique = try allocator.alloc(Vec3, unique_count);
    meshopt.remapVertexBuffer(Vec3, unique, positions, remap);
    for (indices) |*index| index.* = remap[index.*];
    return unique;
}

/// cgltf always NUL-terminates extras, though zmesh types them `?[*]u8` (UPSTREAM.md).
pub fn extrasJson(extras: cgltf.Extras) ?[*:0]const u8 {
    return @ptrCast(extras.data);
}

pub fn slice(comptime T: type, items: ?[*]T, len: usize) []T {
    return if (items) |many| many[0..len] else &.{};
}

/// The index of `item` in `items`, which must hold it.
pub fn indexOf(comptime T: type, items: []const T, item: *const T) u32 {
    return @intCast(@divExact(@intFromPtr(item) - @intFromPtr(items.ptr), @sizeOf(T)));
}

pub fn reflectPoint(v: [3]f32) Vec3 {
    return .{ .x = -v[0], .y = v[1], .z = v[2] };
}

pub fn reflectQuat(q: [4]f32) Quat {
    return .{ .x = q[0], .y = -q[1], .z = -q[2], .w = q[3] };
}

/// `S * M * S` negates the elements in exactly one of the X row and the X
/// column. That set is symmetric, so glTF's column-major array maps to our
/// row-vector `Mat4` (its transpose) element for element.
pub fn reflectMatrix(m: [16]f32) Mat4 {
    var result: Mat4 = .{ .m = m };
    for (&result.m, 0..) |*element, i| {
        if ((i / 4 == 0) != (i % 4 == 0)) element.* = -element.*;
    }
    return result;
}

test "a reflected tangent keeps its bitangent reflected too" {
    const normal = [3]f32{ 0, 0, 1 };
    const tangent = [4]f32{ 1, 0, 0, 1 };
    const original = (Vec3{ .x = normal[0], .y = normal[1], .z = normal[2] }).cross(.{ .x = tangent[0], .y = tangent[1], .z = tangent[2] }).scale(tangent[3]);
    const reflected = reflectTangent(tangent);
    const bitangent = reflectPoint(normal).cross(.{ .x = reflected[0], .y = reflected[1], .z = reflected[2] }).scale(reflected[3]);
    try std.testing.expectEqual(reflectPoint(.{ original.x, original.y, original.z }), bitangent);
}
