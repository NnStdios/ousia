//! Lightmap UVs for a map's render mesh, from xatlas: the mesh is cut into
//! charts, which are packed into one atlas at a fixed texel density, with
//! padding between them and every chart on 4-texel blocks so block
//! compression never mixes two charts. Vertices on chart seams are split.

const std = @import("std");
const core = @import("core");
const xatlas = @import("xatlas");
const format = core.map_format;
const Map = format.Map;

/// The atlas's size in texels; `Vertex.lightmap_uv` spans it 0 to 1.
pub const Atlas = struct {
    width: u32,
    height: u32,
};

/// A render mesh with lightmap UVs; free with `deinit`.
pub const Charted = struct {
    /// Copies of the input vertices, split on chart seams, each with its `lightmap_uv`.
    vertices: []format.Vertex,
    /// The input's triangles in the same order, so surfaces stay valid.
    indices: []u32,
    atlas: Atlas,

    pub fn deinit(charted: *Charted, allocator: std.mem.Allocator) void {
        allocator.free(charted.vertices);
        allocator.free(charted.indices);
        charted.* = undefined;
    }
};

pub const Options = struct {
    /// World size of one texel, m.
    texel_size: f32,
    /// Texels kept free around each chart, so filtering never reads
    /// another chart.
    padding: u32,
    /// Keep the mesh's own `lightmap_uv` (authored in Blender as a second
    /// UV map) as the charts, and only pack them.
    use_authored_uvs: bool = false,
};

pub const Error = error{ OutOfMemory, ChartingFailed };

/// Charts `map`'s render mesh onto one atlas. The result is allocated with
/// `allocator`.
pub fn generate(allocator: std.mem.Allocator, map: Map, options: Options) Error!Charted {
    const atlas = xatlas.xatlasCreate() orelse return error.OutOfMemory;
    defer xatlas.xatlasDestroy(atlas);

    var mesh: xatlas.xatlasMeshDecl = undefined;
    xatlas.xatlasMeshDeclInit(&mesh);
    const stride = @sizeOf(format.Vertex);
    mesh.vertexCount = @intCast(map.vertices.len);
    mesh.vertexPositionData = @ptrCast(&map.vertices[0].position);
    mesh.vertexPositionStride = stride;
    mesh.vertexNormalData = @ptrCast(&map.vertices[0].normal);
    mesh.vertexNormalStride = stride;
    if (options.use_authored_uvs) {
        mesh.vertexUvData = @ptrCast(&map.vertices[0].lightmap_uv);
        mesh.vertexUvStride = stride;
    }
    mesh.indexData = map.indices.ptr;
    mesh.indexCount = @intCast(map.indices.len);
    mesh.indexFormat = xatlas.XATLAS_INDEX_FORMAT_UINT32;
    if (xatlas.xatlasAddMesh(atlas, &mesh, 1) != xatlas.XATLAS_ADD_MESH_ERROR_SUCCESS) return error.ChartingFailed;

    var chart_options: xatlas.xatlasChartOptions = undefined;
    xatlas.xatlasChartOptionsInit(&chart_options);
    chart_options.useInputMeshUvs = options.use_authored_uvs;
    var pack_options: xatlas.xatlasPackOptions = undefined;
    xatlas.xatlasPackOptionsInit(&pack_options);
    pack_options.texelsPerUnit = 1 / options.texel_size;
    pack_options.padding = options.padding;
    pack_options.bilinear = true;
    pack_options.blockAlign = true;
    xatlas.xatlasGenerate(atlas, &chart_options, &pack_options);
    if (atlas.*.meshCount != 1 or atlas.*.width == 0 or atlas.*.height == 0) return error.ChartingFailed;

    const output = atlas.*.meshes[0];
    if (output.indexCount != map.indices.len) return error.ChartingFailed;
    const width: f32 = @floatFromInt(atlas.*.width);
    const height: f32 = @floatFromInt(atlas.*.height);
    const vertices = try allocator.alloc(format.Vertex, output.vertexCount);
    errdefer allocator.free(vertices);
    for (vertices, output.vertexArray[0..output.vertexCount]) |*vertex, charted| {
        vertex.* = map.vertices[charted.xref];
        vertex.lightmap_uv = .{ .x = charted.uv[0] / width, .y = charted.uv[1] / height };
    }
    const indices = try allocator.dupe(u32, output.indexArray[0..output.indexCount]);
    return .{ .vertices = vertices, .indices = indices, .atlas = .{ .width = atlas.*.width, .height = atlas.*.height } };
}

const testing = std.testing;
const Vec3 = core.math.Vec3;

/// Two unit quads at right angles (an L), plus a far-off quad.
fn testMap(allocator: std.mem.Allocator) !Map {
    const up: Vec3 = .{ .x = 0, .y = 1, .z = 0 };
    const back: Vec3 = .{ .x = 0, .y = 0, .z = -1 };
    const corners = [_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    var vertices: std.ArrayList(format.Vertex) = .empty;
    errdefer vertices.deinit(allocator);
    var indices: std.ArrayList(u32) = .empty;
    errdefer indices.deinit(allocator);
    for (0..3) |quad| {
        const first: u32 = @intCast(vertices.items.len);
        for (corners) |c| {
            const position: Vec3 = switch (quad) {
                0 => .{ .x = c[0], .y = 0, .z = c[1] },
                1 => .{ .x = c[0], .y = c[1], .z = 0 },
                else => .{ .x = 10 + c[0], .y = 0, .z = c[1] },
            };
            try vertices.append(allocator, .{ .position = position, .normal = if (quad == 1) back else up, .uv = .{ .x = 0, .y = 0 } });
        }
        try indices.appendSlice(allocator, &.{ first, first + 2, first + 1, first, first + 3, first + 2 });
    }
    return .{ .vertices = try vertices.toOwnedSlice(allocator), .indices = try indices.toOwnedSlice(allocator) };
}

test "charts land inside the atlas, on blocks, without overlapping" {
    var original = try testMap(testing.allocator);
    defer original.deinit(testing.allocator);
    const texel_size = 0.125;
    var map = try generate(testing.allocator, original, .{ .texel_size = texel_size, .padding = 2 });
    defer map.deinit(testing.allocator);
    const atlas = map.atlas;
    try testing.expect(atlas.width % 4 == 0 and atlas.height % 4 == 0);
    try testing.expectEqual(@as(usize, 18), map.indices.len);

    const triangles = std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(map.indices));
    var corners: [6][3][2]f32 = undefined;
    for (triangles, &corners) |triangle, *texels| {
        for (triangle, texels) |index, *corner| {
            const uv = map.vertices[index].lightmap_uv;
            try testing.expect(uv.x >= 0 and uv.x <= 1 and uv.y >= 0 and uv.y <= 1);
            corner.* = .{ uv.x * @as(f32, @floatFromInt(atlas.width)), uv.y * @as(f32, @floatFromInt(atlas.height)) };
        }
    }
    // Each unit quad covers about (1 / texel_size)^2 texels, however its
    // chart is turned; xatlas stretches charts by up to 4 texels a side to
    // fill their blocks.
    for (0..3) |quad| {
        const area = triangleArea(corners[quad * 2]) + triangleArea(corners[quad * 2 + 1]);
        const side = 1 / texel_size;
        try testing.expect(area >= side * side * 0.95 and area <= (side + 4) * (side + 4));
    }
    // No texel centre lies in two quads' charts.
    for (0..atlas.height) |y| {
        for (0..atlas.width) |x| {
            const centre: [2]f32 = .{ @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5 };
            var quads: u32 = 0;
            for (0..3) |quad| {
                if (contains(corners[quad * 2], centre) or contains(corners[quad * 2 + 1], centre)) quads += 1;
            }
            try testing.expect(quads <= 1);
        }
    }
    // Every vertex is a copy of an input vertex.
    for (map.vertices) |vertex| {
        for (original.vertices) |o| {
            if (std.meta.eql(o.position, vertex.position) and std.meta.eql(o.normal, vertex.normal)) break;
        } else return error.TestUnexpectedResult;
    }
}

fn triangleArea(t: [3][2]f32) f32 {
    return @abs((t[1][0] - t[0][0]) * (t[2][1] - t[0][1]) - (t[2][0] - t[0][0]) * (t[1][1] - t[0][1])) / 2;
}

fn contains(t: [3][2]f32, p: [2]f32) bool {
    var sign: [3]f32 = undefined;
    for (&sign, 0..) |*s, i| {
        const a = t[i];
        const b = t[(i + 1) % 3];
        s.* = (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]);
    }
    return (sign[0] > 0 and sign[1] > 0 and sign[2] > 0) or (sign[0] < 0 and sign[1] < 0 and sign[2] < 0);
}
