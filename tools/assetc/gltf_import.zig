//! glTF 2.0 (`.gltf` or `.glb`) to a packed `model_format.Model`: meshes,
//! materials, the node tree with custom properties, skins, and animations,
//! reflected into our frame (see `gltf.zig`), and the images its materials use.

const std = @import("std");
const core = @import("core");
const gltf = @import("gltf.zig");
const material_source = @import("material_source.zig");
const material_textures = @import("material_textures.zig");
const MaterialList = @import("MaterialList.zig");
const tangents = @import("tangents.zig");
const cgltf = gltf.cgltf;
const format = core.model_format;
const Model = format.Model;
const Vec3 = core.math.Vec3;
const Quat = core.math.Quat;
const Mat4 = core.math.Mat4;
const Error = gltf.Error;
const fail = gltf.fail;
const unsupported = gltf.unsupported;
const slice = gltf.slice;
const indexOf = gltf.indexOf;

/// What an import produces; free with `deinit`.
pub const Imported = struct {
    /// Its slices are owned by the importing allocator.
    model: Model,
    /// What its textures are made of; they get paths from `texture_packing`.
    images: material_textures.Images,

    pub fn deinit(imported: *Imported, allocator: std.mem.Allocator) void {
        imported.model.deinit(allocator);
        imported.images.deinit(allocator);
    }
};

/// Imports the glTF at `path`, whose external buffers are found beside it.
/// `materialx` is the text of the document beside it, if there is one.
/// Messages, including warnings for skipped data, go to `diagnostics`.
pub fn importFile(allocator: std.mem.Allocator, path: [:0]const u8, materialx: ?[]const u8, diagnostics: *std.Io.Writer) Error!Imported {
    const data = try gltf.parseFile(path, diagnostics);
    defer cgltf.free(data);
    return importData(allocator, data, materialx, diagnostics);
}

/// Like `importFile`, for a glTF or GLB held in memory whose buffers are
/// embedded (GLB chunk or `data:` URIs).
pub fn importBytes(allocator: std.mem.Allocator, bytes: []const u8, materialx: ?[]const u8, diagnostics: *std.Io.Writer) Error!Imported {
    const data = try gltf.parseBytes(bytes, diagnostics);
    defer cgltf.free(data);
    return importData(allocator, data, materialx, diagnostics);
}

fn importData(allocator: std.mem.Allocator, data: *cgltf.Data, materialx: ?[]const u8, diagnostics: *std.Io.Writer) Error!Imported {
    var builder: Builder = .{
        .allocator = allocator,
        .data = data,
        .diagnostics = diagnostics,
        .images = try .init(allocator, data, diagnostics),
    };
    defer builder.deinit();
    try builder.addMaterials(materialx);
    try builder.addMeshes();
    try builder.addNodes();
    try builder.addSkins();
    try builder.addAnimations();
    var model = try builder.finish();
    errdefer model.deinit(allocator);
    std.debug.assert(format.validate(model));
    return .{ .model = model, .images = try builder.images.finish() };
}

/// The sections `Builder` collects itself, in lists named like them.
const own_sections = .{ "strings", "vertices", "indices", "primitives", "meshes", "nodes", "skins", "joints", "inverse_binds", "animations", "channels", "key_times", "key_values" };

/// Collects each section in lists, then hands them over as one `Model`.
const Builder = struct {
    allocator: std.mem.Allocator,
    data: *cgltf.Data,
    diagnostics: *std.Io.Writer,
    images: material_textures.Collector,
    materials: MaterialList = .{},
    strings: std.ArrayList(u8) = .empty,
    vertices: std.ArrayList(format.Vertex) = .empty,
    indices: std.ArrayList(u32) = .empty,
    primitives: std.ArrayList(format.Primitive) = .empty,
    meshes: std.ArrayList(format.Mesh) = .empty,
    nodes: std.ArrayList(format.Node) = .empty,
    skins: std.ArrayList(format.Skin) = .empty,
    joints: std.ArrayList(u32) = .empty,
    inverse_binds: std.ArrayList(Mat4) = .empty,
    animations: std.ArrayList(format.Animation) = .empty,
    channels: std.ArrayList(format.Channel) = .empty,
    key_times: std.ArrayList(f32) = .empty,
    key_values: std.ArrayList(f32) = .empty,
    /// Our index of each glTF node; ours are reordered parents first.
    node_order: []u32 = &.{},

    fn deinit(builder: *Builder) void {
        inline for (own_sections) |name| @field(builder, name).deinit(builder.allocator);
        builder.materials.deinit(builder.allocator);
        builder.allocator.free(builder.node_order);
        builder.images.deinit();
    }

    fn finish(builder: *Builder) Error!Model {
        var model: Model = .{};
        errdefer model.deinit(builder.allocator);
        try builder.materials.moveTo(builder.allocator, &model);
        inline for (own_sections) |name| {
            if (@field(builder, name).items.len > std.math.maxInt(u32)) {
                return unsupported(builder.diagnostics, "the model has too many " ++ name, .{});
            }
            @field(model, name) = try @field(builder, name).toOwnedSlice(builder.allocator);
        }
        return model;
    }

    fn string(builder: *Builder, text: ?[*:0]const u8) Error!format.Str {
        return builder.stringOf(std.mem.span(text orelse return .empty));
    }

    fn stringOf(builder: *Builder, bytes: []const u8) Error!format.Str {
        const offset = try count(builder, builder.strings.items.len);
        try builder.strings.appendSlice(builder.allocator, bytes);
        return .{ .offset = offset, .len = try count(builder, bytes.len) };
    }

    fn count(builder: *Builder, n: usize) Error!u32 {
        return std.math.cast(u32, n) orelse unsupported(builder.diagnostics, "the model is over 4 GiB", .{});
    }

    fn addMaterials(builder: *Builder, materialx: ?[]const u8) Error!void {
        var source: material_source.MaterialSource = try .init(builder.allocator, &builder.images, materialx);
        defer source.deinit();
        for (slice(cgltf.Material, builder.data.materials, builder.data.materials_count)) |*material| {
            var description = try source.describe(material);
            description.material.name = try builder.string(material.name);
            try builder.materials.append(builder.allocator, description);
        }
        try source.finish(&builder.materials);
    }

    fn addMeshes(builder: *Builder) Error!void {
        for (slice(cgltf.Mesh, builder.data.meshes, builder.data.meshes_count)) |mesh| {
            const first_primitive = try builder.count(builder.primitives.items.len);
            for (mesh.primitives[0..mesh.primitives_count]) |*primitive| {
                try builder.addPrimitive(mesh.name, primitive);
            }
            try builder.meshes.append(builder.allocator, .{
                .name = try builder.string(mesh.name),
                .first_primitive = first_primitive,
                .primitive_count = try builder.count(mesh.primitives_count),
            });
        }
    }

    fn addPrimitive(builder: *Builder, mesh_name: ?[*:0]const u8, primitive: *const cgltf.Primitive) Error!void {
        const name = std.mem.span(mesh_name orelse "(unnamed)");
        try gltf.checkPrimitive(name, primitive, builder.diagnostics);
        const attributes = try gltf.Attributes.find(name, primitive, builder.diagnostics);

        const vertices = try builder.allocator.alloc(format.Vertex, attributes.position.count);
        defer builder.allocator.free(vertices);
        for (vertices, 0..) |*vertex, i| vertex.* = try builder.readVertex(name, attributes, i);

        const indices = try gltf.readIndices(builder.allocator, name, primitive, vertices.len, builder.diagnostics);
        defer builder.allocator.free(indices);
        gltf.reverseWinding(indices);
        if (attributes.tangent == null) try tangents.compute(format.Vertex, builder.allocator, vertices, indices);
        const material = materialIndex(builder.data, primitive.material);
        // After the tangents, which follow the UV map itself, as Blender's do.
        const uv = builder.materials.uvOf(if (material == format.none) null else material);
        for (vertices) |*vertex| vertex.uv = uv.apply(vertex.uv);
        try builder.appendOptimized(vertices, indices, material);
    }

    fn readVertex(builder: *Builder, mesh_name: []const u8, attributes: gltf.Attributes, i: usize) Error!format.Vertex {
        var position: [3]f32 = undefined;
        var normal: [3]f32 = undefined;
        var uv: [2]f32 = @splat(0);
        _ = attributes.position.readFloat(i, &position);
        _ = attributes.normal.readFloat(i, &normal);
        if (attributes.uv) |accessor| _ = accessor.readFloat(i, &uv);
        var vertex: format.Vertex = .{
            .position = gltf.reflectPoint(position),
            .normal = gltf.reflectPoint(normal).normalized(),
            .uv = .{ .x = uv[0], .y = uv[1] },
            .color = gltf.colorBytes(attributes.readColor(i)),
        };
        if (attributes.readTangent(i)) |tangent| vertex.tangent = tangent;
        if (attributes.joints) |joints_accessor| {
            const weights_accessor = attributes.weights orelse return fail(builder.diagnostics, "mesh '{s}': joints without weights", .{mesh_name});
            var joints: [4]u32 = undefined;
            var weights: [4]f32 = undefined;
            _ = joints_accessor.readUint(i, &joints);
            _ = weights_accessor.readFloat(i, &weights);
            for (&vertex.joints, joints) |*packed_joint, joint| {
                packed_joint.* = std.math.cast(u16, joint) orelse return unsupported(builder.diagnostics, "mesh '{s}': over 65536 joints", .{mesh_name});
            }
            vertex.weights = quantizeWeights(weights);
        }
        return vertex;
    }

    fn appendOptimized(builder: *Builder, vertices: []const format.Vertex, indices: []const u32, material: u32) Error!void {
        const optimized = try gltf.optimize(format.Vertex, builder.allocator, vertices, indices);
        defer optimized.deinit(builder.allocator);
        try builder.primitives.append(builder.allocator, .{
            .first_vertex = try builder.count(builder.vertices.items.len),
            .vertex_count = try builder.count(optimized.vertices.len),
            .first_index = try builder.count(builder.indices.items.len),
            .index_count = try builder.count(optimized.indices.len),
            .material = material,
        });
        try builder.vertices.appendSlice(builder.allocator, optimized.vertices);
        try builder.indices.appendSlice(builder.allocator, optimized.indices);
    }

    /// Adds every node, parents before children, so `parent < index` holds.
    fn addNodes(builder: *Builder) Error!void {
        const gltf_nodes = slice(cgltf.Node, builder.data.nodes, builder.data.nodes_count);
        builder.node_order = try builder.allocator.alloc(u32, gltf_nodes.len);
        const order = try builder.allocator.alloc(*const cgltf.Node, gltf_nodes.len);
        defer builder.allocator.free(order);

        var placed: usize = 0;
        for (gltf_nodes) |*node| {
            if (node.parent == null) {
                order[placed] = node;
                placed += 1;
            }
        }
        var next: usize = 0;
        while (next < placed) : (next += 1) {
            const parent = order[next];
            for (slice(*cgltf.Node, parent.children, parent.children_count)) |child| {
                order[placed] = child;
                placed += 1;
            }
        }
        std.debug.assert(placed == gltf_nodes.len); // cgltf.validate rejects cycles and shared children
        for (order, 0..) |node, i| builder.node_order[indexOf(cgltf.Node, gltf_nodes, node)] = @intCast(i);

        for (order) |node| try builder.nodes.append(builder.allocator, try builder.packNode(node));
    }

    fn packNode(builder: *Builder, node: *const cgltf.Node) Error!format.Node {
        const name = std.mem.span(node.name orelse "(unnamed)");
        if (node.has_matrix != 0) {
            return unsupported(builder.diagnostics, "node '{s}': matrix transforms are not supported; export translation, rotation, and scale", .{name});
        }
        if (node.weights_count != 0) {
            try builder.diagnostics.print("node '{s}': morph weights are not supported and were dropped\n", .{name});
        }
        const nodes = slice(cgltf.Node, builder.data.nodes, builder.data.nodes_count);
        var packed_node: format.Node = .{
            .name = try builder.string(node.name),
            .parent = if (node.parent) |parent| builder.node_order[indexOf(cgltf.Node, nodes, parent)] else format.none,
            .mesh = if (node.mesh) |mesh| indexOf(cgltf.Mesh, slice(cgltf.Mesh, builder.data.meshes, builder.data.meshes_count), mesh) else format.none,
            .skin = if (node.skin) |skin| indexOf(cgltf.Skin, slice(cgltf.Skin, builder.data.skins, builder.data.skins_count), skin) else format.none,
            .properties = try builder.string(gltf.extrasJson(node.extras)),
        };
        if (node.has_translation != 0) packed_node.translation = gltf.reflectPoint(node.translation);
        if (node.has_rotation != 0) packed_node.rotation = gltf.reflectQuat(node.rotation);
        if (node.has_scale != 0) packed_node.scale = .{ .x = node.scale[0], .y = node.scale[1], .z = node.scale[2] };
        return packed_node;
    }

    fn addSkins(builder: *Builder) Error!void {
        const nodes = slice(cgltf.Node, builder.data.nodes, builder.data.nodes_count);
        for (slice(cgltf.Skin, builder.data.skins, builder.data.skins_count)) |skin| {
            const first_joint = try builder.count(builder.joints.items.len);
            for (skin.joints[0..skin.joints_count], 0..) |joint, i| {
                try builder.joints.append(builder.allocator, builder.node_order[indexOf(cgltf.Node, nodes, joint)]);
                var matrix: [16]f32 = Mat4.identity.m;
                if (skin.inverse_bind_matrices) |accessor| _ = accessor.readFloat(i, &matrix);
                try builder.inverse_binds.append(builder.allocator, gltf.reflectMatrix(matrix));
            }
            try builder.skins.append(builder.allocator, .{
                .name = try builder.string(skin.name),
                .first_joint = first_joint,
                .joint_count = try builder.count(skin.joints_count),
            });
        }
    }

    fn addAnimations(builder: *Builder) Error!void {
        for (slice(cgltf.Animation, builder.data.animations, builder.data.animations_count)) |animation| {
            const name = std.mem.span(animation.name orelse "(unnamed)");
            const first_channel = try builder.count(builder.channels.items.len);
            var duration: f32 = 0;
            for (animation.channels[0..animation.channels_count]) |channel| {
                const end = try builder.addChannel(name, channel) orelse continue;
                duration = @max(duration, end);
            }
            try builder.animations.append(builder.allocator, .{
                .name = try builder.string(animation.name),
                .first_channel = first_channel,
                .channel_count = try builder.count(builder.channels.items.len - first_channel),
                .duration = duration,
            });
        }
    }

    /// Adds one channel and returns its last key time, or null when the
    /// channel was skipped.
    fn addChannel(builder: *Builder, animation_name: []const u8, channel: cgltf.AnimationChannel) Error!?f32 {
        const target = channel.target_node orelse return null;
        const path: format.Path = switch (channel.target_path) {
            .translation => .translation,
            .rotation => .rotation,
            .scale => .scale,
            .weights, .invalid => {
                try builder.diagnostics.print("animation '{s}': a {t} channel is not supported and was dropped\n", .{ animation_name, channel.target_path });
                return null;
            },
        };
        const interpolation: format.Interpolation = switch (channel.sampler.interpolation) {
            .step => .step,
            .linear => .linear,
            .cubic_spline => .cubic_spline,
        };
        const sampler = channel.sampler;
        const key_count = sampler.input.count;
        const value_count = key_count * path.components() * interpolation.valuesPerKey();
        if (key_count == 0 or sampler.output.unpackFloatsCount() != value_count) {
            return fail(builder.diagnostics, "animation '{s}': a sampler's key and value counts do not match", .{animation_name});
        }

        const first_time = try builder.count(builder.key_times.items.len);
        const times = try builder.key_times.addManyAsSlice(builder.allocator, key_count);
        _ = sampler.input.unpackFloats(times);
        const first_value = try builder.count(builder.key_values.items.len);
        const values = try builder.key_values.addManyAsSlice(builder.allocator, value_count);
        _ = sampler.output.unpackFloats(values);
        reflectValues(path, values);

        const nodes = slice(cgltf.Node, builder.data.nodes, builder.data.nodes_count);
        try builder.channels.append(builder.allocator, .{
            .node = builder.node_order[indexOf(cgltf.Node, nodes, target)],
            .path = path,
            .interpolation = interpolation,
            .key_count = try builder.count(key_count),
            .first_time = first_time,
            .first_value = first_value,
        });
        return times[times.len - 1];
    }
};

fn materialIndex(data: *const cgltf.Data, material: ?*cgltf.Material) u32 {
    return indexOf(cgltf.Material, slice(cgltf.Material, data.materials, data.materials_count), material orelse return format.none);
}

/// Reflects animation output values in place; cubic-spline tangents
/// reflect like the values they sit beside.
fn reflectValues(path: format.Path, values: []f32) void {
    switch (path) {
        .translation => {
            var i: usize = 0;
            while (i < values.len) : (i += 3) values[i] = -values[i];
        },
        .rotation => {
            var i: usize = 0;
            while (i < values.len) : (i += 4) {
                values[i + 1] = -values[i + 1];
                values[i + 2] = -values[i + 2];
            }
        },
        .scale => {},
    }
}

/// Weights to 16-bit unsigned normalised values summing to exactly 65535;
/// rounding error goes to the largest. A vertex with no weight is bound
/// wholly to its first joint.
fn quantizeWeights(weights: [4]f32) [4]u16 {
    var sum: f32 = 0;
    for (weights) |weight| sum += @max(weight, 0);
    if (sum <= 0) return .{ std.math.maxInt(u16), 0, 0, 0 };
    var quantized: [4]u16 = undefined;
    var total: i32 = 0;
    var largest: usize = 0;
    for (&quantized, weights, 0..) |*q, weight, i| {
        q.* = @intFromFloat(@round(@max(weight, 0) / sum * std.math.maxInt(u16)));
        total += q.*;
        if (weight > weights[largest]) largest = i;
    }
    quantized[largest] = @intCast(@as(i32, quantized[largest]) + std.math.maxInt(u16) - total);
    return quantized;
}

const testing = std.testing;

/// One skinned triangle on a child node, its root node as the joint, and a
/// translation animation on the root, all in a single embedded buffer.
fn testGltf(allocator: std.mem.Allocator) ![]u8 {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    const w = &buffer.writer;
    const floats = struct {
        fn write(writer: *std.Io.Writer, values: []const f32) !void {
            for (values) |v| try writer.writeInt(u32, @bitCast(v), .little);
        }
    }.write;
    try floats(w, &.{ 1, 0, 0, 0, 1, 0, 0, 0, 1 }); // 0: positions
    try floats(w, &.{ 1, 0, 0, 1, 0, 0, 1, 0, 0 }); // 36: normals
    for ([_]u16{ 0, 1, 2, 0 }) |index| try w.writeInt(u16, index, .little); // 72: indices + padding
    try w.splatByteAll(0, 12); // 80: joints
    try floats(w, &.{ 1, 0, 0, 0, 0.5, 0.5, 0, 0, 0, 0, 0, 0 }); // 92: weights
    try floats(w, &.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 2, 3, 4, 1 }); // 140: inverse bind
    try floats(w, &.{ 0, 1 }); // 204: key times
    try floats(w, &.{ 0, 0, 0, 5, 6, 7 }); // 212: key values
    const bin = buffer.written();

    const encoder = std.base64.standard.Encoder;
    const base64 = try allocator.alloc(u8, encoder.calcSize(bin.len));
    defer allocator.free(base64);
    _ = encoder.encode(base64, bin);

    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},
        \\"buffers":[{{"byteLength":{d},"uri":"data:application/octet-stream;base64,{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":{d}}}],
        \\"accessors":[
        \\ {{"bufferView":0,"byteOffset":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,1]}},
        \\ {{"bufferView":0,"byteOffset":36,"componentType":5126,"count":3,"type":"VEC3"}},
        \\ {{"bufferView":0,"byteOffset":72,"componentType":5123,"count":3,"type":"SCALAR"}},
        \\ {{"bufferView":0,"byteOffset":80,"componentType":5121,"count":3,"type":"VEC4"}},
        \\ {{"bufferView":0,"byteOffset":92,"componentType":5126,"count":3,"type":"VEC4"}},
        \\ {{"bufferView":0,"byteOffset":140,"componentType":5126,"count":1,"type":"MAT4"}},
        \\ {{"bufferView":0,"byteOffset":204,"componentType":5126,"count":2,"type":"SCALAR","min":[0],"max":[1]}},
        \\ {{"bufferView":0,"byteOffset":212,"componentType":5126,"count":2,"type":"VEC3"}}],
        \\"materials":[{{"name":"paint","pbrMetallicRoughness":{{"baseColorFactor":[1,0.5,0.25,1]}}}}],
        \\"meshes":[{{"name":"tri","primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1,"JOINTS_0":3,"WEIGHTS_0":4}},"indices":2,"material":0}}]}}],
        \\"skins":[{{"joints":[1],"inverseBindMatrices":5}}],
        \\"nodes":[
        \\ {{"name":"child","mesh":0,"skin":0,"translation":[1,2,3],"rotation":[0.1,0.2,0.3,0.927],"extras":{{"spawn":"t"}}}},
        \\ {{"name":"root","children":[0]}}],
        \\"scenes":[{{"nodes":[1]}}],
        \\"animations":[{{"name":"slide","channels":[{{"sampler":0,"target":{{"node":1,"path":"translation"}}}}],
        \\ "samplers":[{{"input":6,"output":7,"interpolation":"LINEAR"}}]}}]}}
    , .{ bin.len, base64, bin.len });
}

fn importTestGltf(text: []const u8) !Model {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var imported = importBytes(testing.allocator, text, null, &diagnostics.writer) catch |err| {
        std.debug.print("{s}", .{diagnostics.written()});
        return err;
    };
    imported.images.deinit(testing.allocator);
    return imported.model;
}

test "nodes come parents first, reflected, with their properties" {
    const text = try testGltf(testing.allocator);
    defer testing.allocator.free(text);
    var model = try importTestGltf(text);
    defer model.deinit(testing.allocator);

    try testing.expectEqual(2, model.nodes.len);
    try testing.expectEqualStrings("root", model.string(model.nodes[0].name));
    const child = model.nodes[1];
    try testing.expectEqualStrings("child", model.string(child.name));
    try testing.expectEqual(0, child.parent);
    try testing.expectEqual(Vec3{ .x = -1, .y = 2, .z = 3 }, child.translation);
    try testing.expectEqual(Quat{ .x = 0.1, .y = -0.2, .z = -0.3, .w = 0.927 }, child.rotation);
    try testing.expectEqualStrings("{\"spawn\":\"t\"}", model.string(child.properties));
    try testing.expectEqual(0, child.mesh);
    try testing.expectEqual(0, child.skin);
}

test "triangles are reflected and still face outward" {
    const text = try testGltf(testing.allocator);
    defer testing.allocator.free(text);
    var model = try importTestGltf(text);
    defer model.deinit(testing.allocator);

    const primitive = model.primitives[0];
    try testing.expectEqual(3, primitive.vertex_count);
    try testing.expectEqual(0, primitive.material);
    const v = model.vertices[primitive.first_vertex..][0..3];
    const i = model.indices[primitive.first_index..][0..3];
    const a = v[i[0]].position;
    const face = v[i[1]].position.sub(a).cross(v[i[2]].position.sub(a));
    // The glTF triangle faced (1, 1, 1); reflected, it faces (-1, 1, 1).
    try testing.expect(face.dot(.{ .x = -1, .y = 1, .z = 1 }) > 0);
    for (v) |vertex| try testing.expectEqual(Vec3{ .x = -1, .y = 0, .z = 0 }, vertex.normal);
    try testing.expectEqual(1, model.materials.len);
    try testing.expectEqual([3]f32{ 1, 0.5, 0.25 }, model.materials[0].base_color.value);
}

test "a material's placement of its images moves the mesh's UVs" {
    const text = try testGltf(testing.allocator);
    defer testing.allocator.free(text);
    const placed = try std.mem.replaceOwned(u8, testing.allocator, text, "\"baseColorFactor\":[1,0.5,0.25,1]}}],",
        \\"baseColorTexture":{"index":0,"extensions":{"KHR_texture_transform":{"offset":[0.5,0.25]}}}}}],
        \\"textures":[{"source":0}],"images":[{"uri":"a.png"}],
    );
    defer testing.allocator.free(placed);
    var model = try importTestGltf(placed);
    defer model.deinit(testing.allocator);
    try testing.expectEqual(1, model.textures.len);
    for (model.vertices) |vertex| try testing.expectEqual(core.math.Vec2{ .x = 0.5, .y = 0.25 }, vertex.uv);
}

test "skins reflect their inverse binds and keep weights summing to one" {
    const text = try testGltf(testing.allocator);
    defer testing.allocator.free(text);
    var model = try importTestGltf(text);
    defer model.deinit(testing.allocator);

    try testing.expectEqual(1, model.skins.len);
    try testing.expectEqualSlices(u32, &.{0}, model.joints);
    const translation = model.inverse_binds[0].m[12..15];
    try testing.expectEqualSlices(f32, &.{ -2, 3, 4 }, translation);
    for (model.vertices) |vertex| {
        var sum: u32 = 0;
        for (vertex.weights) |weight| sum += weight;
        try testing.expectEqual(std.math.maxInt(u16), sum);
    }
}

test "animations are reflected and keep their timing" {
    const text = try testGltf(testing.allocator);
    defer testing.allocator.free(text);
    var model = try importTestGltf(text);
    defer model.deinit(testing.allocator);

    try testing.expectEqual(1, model.animations.len);
    try testing.expectEqualStrings("slide", model.string(model.animations[0].name));
    try testing.expectEqual(1, model.animations[0].duration);
    const channel = model.channels[0];
    try testing.expectEqual(0, channel.node);
    try testing.expectEqual(.translation, channel.path);
    try testing.expectEqual(.linear, channel.interpolation);
    try testing.expectEqualSlices(f32, &.{ 0, 1 }, model.key_times);
    try testing.expectEqualSlices(f32, &.{ -0.0, 0, 0, -5, 6, 7 }, model.key_values);
}

test "an imported model encodes and decodes" {
    const text = try testGltf(testing.allocator);
    defer testing.allocator.free(text);
    var model = try importTestGltf(text);
    defer model.deinit(testing.allocator);
    const bytes = try format.encode(testing.allocator, model);
    defer testing.allocator.free(bytes);
    var decoded = try format.decode(testing.allocator, bytes);
    defer decoded.deinit(testing.allocator);
    try testing.expectEqual(model.vertices.len, decoded.vertices.len);
}

test "non-triangle primitives are refused with a message naming the mesh" {
    const text = try testGltf(testing.allocator);
    defer testing.allocator.free(text);
    const lines = try std.mem.replaceOwned(u8, testing.allocator, text, "\"indices\":2,", "\"indices\":2,\"mode\":1,");
    defer testing.allocator.free(lines);

    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    try testing.expectError(error.Unsupported, importBytes(testing.allocator, lines, null, &diagnostics.writer));
    try testing.expect(std.mem.indexOf(u8, diagnostics.written(), "mesh 'tri'") != null);
}

test "weights quantize to exactly one" {
    for ([_][4]f32{ .{ 1, 0, 0, 0 }, .{ 0.5, 0.5, 0, 0 }, .{ 1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0, 0 }, .{ 0.2, 0.2, 0.3, 0.3 }, .{ 0, 0, 0, 0 } }) |weights| {
        var sum: u32 = 0;
        for (quantizeWeights(weights)) |weight| sum += weight;
        try testing.expectEqual(std.math.maxInt(u16), sum);
    }
}
