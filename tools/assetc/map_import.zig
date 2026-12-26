//! A glTF 2.0 map, as exported from Blender (`doc/MAPS.md`), to a packed
//! `map_format.Map`. Every node's world transform is baked in: mesh nodes
//! become the render and collision meshes, split by their custom
//! properties, and nodes with a `class` property become entities. The
//! render mesh is split into one surface per material and grid cell, so
//! the game can skip surfaces out of view. Import reflects into our frame
//! as `gltf.zig` describes.

const std = @import("std");
const core = @import("core");
const gltf = @import("gltf.zig");
const tangents = @import("tangents.zig");
const lighting = @import("lighting.zig");
const acoustics_bake = @import("acoustics_bake.zig");
const material_source = @import("material_source.zig");
const material_textures = @import("material_textures.zig");
const MaterialList = @import("MaterialList.zig");
const cgltf = gltf.cgltf;
const format = core.map_format;
const Map = format.Map;
const Vec3 = core.math.Vec3;
const Quat = core.math.Quat;
const Mat4 = core.math.Mat4;
const Error = gltf.Error;
const fail = gltf.fail;
const unsupported = gltf.unsupported;
const slice = gltf.slice;
const indexOf = gltf.indexOf;

/// Custom property of a material naming how it changes sound; see `doc/MAPS.md`.
const substance_property = "substance";
const warmth_property = "warmth";
/// Custom property naming a node's entity class; see `doc/MAPS.md`.
const class_property = "class";
/// Custom property of a mesh drawn but not collided with.
const no_collision_property = "no_collision";
const no_overlays_property = "no_overlays";
/// Custom properties of movers; see `doc/MAPS.md`.
const mover_move_property = "move";
const mover_turn_property = "turn_degrees";
const mover_travel_property = "travel_seconds";
const mover_wait_property = "wait_seconds";
const mover_blocked_property = "blocked";
/// How long a door stays open by default, s.
const mover_door_wait_seconds = 3;
/// How long a platform waits at each end by default, s.
const mover_platform_wait_seconds = 1;
/// Custom property of a mesh collided with but not drawn.
const no_render_property = "no_render";
/// Custom property of a mesh that stops players and nothing else.
const players_only_property = "players_only";
const dynamic_property = "dynamic";
/// The `class` of an empty placing a reflection probe by hand; see `doc/MAPS.md`.
const reflection_probe_class = "reflection_probe";
/// Custom property of a reflection probe's empty: its `ReflectionProbe.blend_distance`, m.
const reflection_blend_property = "blend_distance";
/// A hand-placed reflection probe's blend distance when it does not say.
const reflection_blend_default = 1;

/// Render triangles are grouped into cubes this many metres wide, by their
/// centre: smaller culls more finely, larger costs fewer draws.
const cell_size = 16;

/// Blender's glTF exporter writes lights in its default lighting mode
/// (Standard) as candela and lux: watts times this. Dividing it back gives
/// W/sr and W/m^2, the units Cycles lights in.
const watts_to_lumens = 683;

/// A converted map, the images its materials use, and how it is lit.
pub const Imported = struct {
    /// Owned by the allocator given to the import (`Map.deinit`).
    map: Map,
    /// What its textures are made of; they get paths from `texture_packing`.
    images: material_textures.Images,
    /// From the scene's custom properties; `lightmap_image` is owned by that allocator.
    lighting: lighting.Settings,
    /// From the scene's custom properties too.
    acoustics_bake: acoustics_bake.Settings,
    /// Whether every render vertex has authored lightmap UVs (a second UV map).
    has_lightmap_uvs: bool,

    pub fn deinit(imported: *Imported, allocator: std.mem.Allocator) void {
        imported.map.deinit(allocator);
        imported.images.deinit(allocator);
        if (imported.lighting.lightmap_image) |path| allocator.free(path);
    }
};

/// Imports the glTF map at `path`, whose external buffers are found beside
/// it. `materialx` is the text of the document beside it, if there is one.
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
    var builder: Builder = try .init(allocator, data, diagnostics);
    defer builder.deinit();
    try builder.addMaterials(materialx);
    for (slice(cgltf.Node, data.nodes, data.nodes_count)) |*node| try builder.addNode(node);
    if (builder.collision_triangles.items.len == 0) return fail(diagnostics, "the map has no collision mesh", .{});
    const settings = try readSceneSettings(allocator, data, diagnostics);
    errdefer if (settings.lighting.lightmap_image) |path| allocator.free(path);
    const has_lightmap_uvs = builder.render_primitives > 0 and builder.render_primitives_with_uv2 == builder.render_primitives;
    if (builder.render_primitives_with_uv2 > 0 and !has_lightmap_uvs) {
        try diagnostics.print("only some meshes have a second UV map, so the lightmap UVs are generated instead\n", .{});
    }
    var map = try builder.finish();
    errdefer map.deinit(allocator);
    std.debug.assert(format.validate(map));
    return .{ .map = map, .images = try builder.images.finish(), .lighting = settings.lighting, .acoustics_bake = settings.acoustics_bake, .has_lightmap_uvs = has_lightmap_uvs };
}

/// What a node's custom properties ask of the importer.
const Properties = struct {
    /// Borrowed from the parsed JSON.
    class: ?[]const u8 = null,
    no_collision: bool = false,
    no_render: bool = false,
    players_only: bool = false,
    /// A light drawn live by the game instead of baked.
    dynamic: bool = false,
};

/// A render mesh's triangles that share one material, gathered from every
/// node before they are split by cell and optimised into surfaces.
const SurfaceSource = struct {
    vertices: std.ArrayList(format.Vertex) = .empty,
    indices: std.ArrayList(u32) = .empty,
};

/// Collects each section in lists, then hands them over as one `Map`.
const Builder = struct {
    allocator: std.mem.Allocator,
    data: *cgltf.Data,
    diagnostics: *std.Io.Writer,
    strings: std.ArrayList(u8) = .empty,
    materials: MaterialList = .{},
    images: material_textures.Collector,
    /// One per glTF material, then one for triangles without a material.
    sources: []SurfaceSource,
    collision_vertices: std.ArrayList(Vec3) = .empty,
    collision_triangles: std.ArrayList([3]u32) = .empty,
    collision_materials: std.ArrayList(u32) = .empty,
    player_collision_vertices: std.ArrayList(Vec3) = .empty,
    player_collision_triangles: std.ArrayList([3]u32) = .empty,
    entities: std.ArrayList(format.Entity) = .empty,
    lights: std.ArrayList(format.Light) = .empty,
    reflection_probes: std.ArrayList(format.ReflectionProbe) = .empty,
    movers: std.ArrayList(format.Mover) = .empty,
    mover_vertices: std.ArrayList(format.Vertex) = .empty,
    mover_indices: std.ArrayList(u32) = .empty,
    mover_surfaces: std.ArrayList(format.Surface) = .empty,
    mover_collision_vertices: std.ArrayList(Vec3) = .empty,
    mover_collision_triangles: std.ArrayList([3]u32) = .empty,
    render_primitives: usize = 0,
    render_primitives_with_uv2: usize = 0,

    fn init(allocator: std.mem.Allocator, data: *cgltf.Data, diagnostics: *std.Io.Writer) error{OutOfMemory}!Builder {
        var images: material_textures.Collector = try .init(allocator, data, diagnostics);
        errdefer images.deinit();
        const sources = try allocator.alloc(SurfaceSource, data.materials_count + 1);
        @memset(sources, .{});
        return .{ .allocator = allocator, .data = data, .diagnostics = diagnostics, .images = images, .sources = sources };
    }

    fn deinit(builder: *Builder) void {
        const allocator = builder.allocator;
        builder.strings.deinit(allocator);
        builder.materials.deinit(allocator);
        builder.images.deinit();
        for (builder.sources) |*source| {
            source.vertices.deinit(allocator);
            source.indices.deinit(allocator);
        }
        allocator.free(builder.sources);
        builder.collision_vertices.deinit(allocator);
        builder.collision_triangles.deinit(allocator);
        builder.collision_materials.deinit(allocator);
        builder.player_collision_vertices.deinit(allocator);
        builder.player_collision_triangles.deinit(allocator);
        builder.entities.deinit(allocator);
        builder.lights.deinit(allocator);
        builder.reflection_probes.deinit(allocator);
        builder.movers.deinit(allocator);
        builder.mover_vertices.deinit(allocator);
        builder.mover_indices.deinit(allocator);
        builder.mover_surfaces.deinit(allocator);
        builder.mover_collision_vertices.deinit(allocator);
        builder.mover_collision_triangles.deinit(allocator);
    }

    /// Optimises each material's triangles in each cell into one surface
    /// and welds the collision mesh.
    fn finish(builder: *Builder) Error!Map {
        const allocator = builder.allocator;
        var vertices: std.ArrayList(format.Vertex) = .empty;
        defer vertices.deinit(allocator);
        var indices: std.ArrayList(u32) = .empty;
        defer indices.deinit(allocator);
        var surfaces: std.ArrayList(format.Surface) = .empty;
        defer surfaces.deinit(allocator);
        var cell_vertices: std.ArrayList(format.Vertex) = .empty;
        defer cell_vertices.deinit(allocator);
        for (builder.sources, 0..) |source, material| {
            if (source.indices.items.len == 0) continue;
            var cells = try splitByCell(allocator, source);
            defer {
                for (cells.values()) |*cell| cell.deinit(allocator);
                cells.deinit(allocator);
            }
            for (cells.values()) |cell_indices| {
                try compactVertices(allocator, source.vertices.items, cell_indices.items, &cell_vertices);
                const optimized = try gltf.optimize(format.Vertex, allocator, cell_vertices.items, cell_indices.items);
                defer optimized.deinit(allocator);
                const first_vertex = try builder.count(vertices.items.len);
                try surfaces.append(allocator, .{
                    .first_index = try builder.count(indices.items.len),
                    .index_count = try builder.count(optimized.indices.len),
                    .material = if (material < builder.materials.materials.items.len) @intCast(material) else format.none,
                });
                for (optimized.indices) |index| try indices.append(allocator, first_vertex + index);
                try vertices.appendSlice(allocator, optimized.vertices);
            }
        }
        _ = try builder.count(vertices.items.len);
        _ = try builder.count(builder.collision_vertices.items.len);

        var map: Map = .{};
        errdefer map.deinit(allocator);
        map.collision_vertices = try gltf.weld(allocator, builder.collision_vertices.items, builder.collision_triangles.items);
        map.collision_triangles = try builder.collision_triangles.toOwnedSlice(allocator);
        map.collision_materials = try builder.collision_materials.toOwnedSlice(allocator);
        map.player_collision_vertices = try gltf.weld(allocator, builder.player_collision_vertices.items, builder.player_collision_triangles.items);
        map.player_collision_triangles = try builder.player_collision_triangles.toOwnedSlice(allocator);
        map.strings = try builder.strings.toOwnedSlice(allocator);
        map.vertices = try vertices.toOwnedSlice(allocator);
        map.indices = try indices.toOwnedSlice(allocator);
        map.surfaces = try surfaces.toOwnedSlice(allocator);
        try builder.materials.moveTo(allocator, &map);
        map.entities = try builder.entities.toOwnedSlice(allocator);
        map.lights = try builder.lights.toOwnedSlice(allocator);
        map.reflection_probes = try builder.reflection_probes.toOwnedSlice(allocator);
        map.movers = try builder.movers.toOwnedSlice(allocator);
        map.mover_vertices = try builder.mover_vertices.toOwnedSlice(allocator);
        map.mover_indices = try builder.mover_indices.toOwnedSlice(allocator);
        map.mover_surfaces = try builder.mover_surfaces.toOwnedSlice(allocator);
        map.mover_collision_vertices = try builder.mover_collision_vertices.toOwnedSlice(allocator);
        map.mover_collision_triangles = try builder.mover_collision_triangles.toOwnedSlice(allocator);
        return map;
    }

    fn string(builder: *Builder, bytes: []const u8) Error!format.Str {
        const offset = try builder.count(builder.strings.items.len);
        try builder.strings.appendSlice(builder.allocator, bytes);
        return .{ .offset = offset, .len = try builder.count(bytes.len) };
    }

    fn count(builder: *Builder, n: usize) Error!u32 {
        return std.math.cast(u32, n) orelse unsupported(builder.diagnostics, "the map is over 4 GiB", .{});
    }

    /// Puts what the custom properties of `material` say on `packed_material`:
    /// the name and the warmth of its substance, for `substances.apply` to
    /// complete, and whether nothing is laid over it.
    fn readMaterialProperties(builder: *Builder, material: *const cgltf.Material, packed_material: *core.material_format.Material) Error!void {
        const name = if (material.name) |text| std.mem.span(text) else "(unnamed)";
        const parsed = try parseExtras(builder.allocator, name, std.mem.span(gltf.extrasJson(material.extras) orelse ""), builder.diagnostics) orelse return;
        defer parsed.deinit();
        packed_material.substance = try readSubstance(builder, parsed.value, name);
        if (parsed.value.object.get(no_overlays_property)) |value| {
            packed_material.no_overlays = @intFromBool(try flag(name, no_overlays_property, value, builder.diagnostics));
        }
    }

    fn addMaterials(builder: *Builder, materialx: ?[]const u8) Error!void {
        var source: material_source.MaterialSource = try .init(builder.allocator, &builder.images, materialx);
        defer source.deinit();
        for (slice(cgltf.Material, builder.data.materials, builder.data.materials_count)) |*material| {
            var description = try source.describe(material);
            const packed_material = &description.material;
            packed_material.name = try builder.string(std.mem.span(material.name orelse ""));
            packed_material.double_sided = @intFromBool(drawsBothSides(packed_material.*));
            try builder.readMaterialProperties(material, packed_material);
            try builder.materials.append(builder.allocator, description);
        }
        try source.finish(&builder.materials);
    }

    /// Moves `vertices`' UVs as `primitive`'s material places its images, once
    /// their tangents, which follow the UV map itself, are known.
    fn placeUvs(builder: *const Builder, vertices: []format.Vertex, primitive: *const cgltf.Primitive) void {
        const uv = builder.materials.uvOf(materialIndex(builder.data, primitive.material));
        for (vertices) |*vertex| vertex.uv = uv.apply(vertex.uv);
    }

    fn addNode(builder: *Builder, node: *const cgltf.Node) Error!void {
        const name = std.mem.span(node.name orelse "(unnamed)");
        const extras = std.mem.span(gltf.extrasJson(node.extras) orelse "");
        const parsed = try parseExtras(builder.allocator, name, extras, builder.diagnostics);
        defer if (parsed) |p| p.deinit();
        const properties = try readProperties(name, if (parsed) |p| p.value else null, node.mesh != null, builder.diagnostics);

        if (properties.class) |class| {
            if (std.meta.stringToEnum(format.MoverKind, class)) |kind| return builder.addMover(node, name, kind, parsed.?.value, extras);
            if (std.mem.eql(u8, class, reflection_probe_class)) return builder.addReflectionProbe(node, name, parsed.?.value);
            if (node.mesh != null) try builder.diagnostics.print("node '{s}': an entity's mesh is not part of the map and was dropped\n", .{name});
            return builder.addEntity(node, name, class, extras);
        }
        if (node.light) |light| {
            try builder.addLight(node, name, light, properties.dynamic);
        } else if (properties.dynamic) {
            try builder.diagnostics.print("node '{s}': '" ++ dynamic_property ++ "' only applies to lights and was ignored\n", .{name});
        }
        const mesh = node.mesh orelse return;
        if (properties.no_collision and properties.no_render) {
            try builder.diagnostics.print("node '{s}': it is neither drawn nor collided with, so it was dropped\n", .{name});
            return;
        }
        const transform: Transform = try .ofNode(node, name, builder.diagnostics);
        for (mesh.primitives[0..mesh.primitives_count]) |*primitive| {
            try builder.addPrimitive(name, primitive, transform, properties);
        }
    }

    fn addEntity(builder: *Builder, node: *const cgltf.Node, name: []const u8, class: []const u8, extras: []const u8) Error!void {
        var rotation: Quat = .identity;
        var ancestor: ?*const cgltf.Node = node;
        while (ancestor) |n| : (ancestor = n.parent) {
            if (n.has_matrix != 0) {
                return unsupported(builder.diagnostics, "node '{s}': matrix transforms are not supported on entities or their parents; export translation, rotation, and scale", .{name});
            }
            if (n.has_rotation != 0) rotation = rotation.mul(gltf.reflectQuat(n.rotation));
        }
        const world = node.transformWorld();
        try builder.entities.append(builder.allocator, .{
            .class = try builder.string(class),
            .position = gltf.reflectPoint(world[12..15].*),
            .rotation = rotation.normalized(),
            .properties = try builder.string(extras),
        });
    }

    /// An empty of the reflection probe class: the probe sits at its origin,
    /// and its box is the world-space bounds of the empty's -1..1 cube.
    fn addReflectionProbe(builder: *Builder, node: *const cgltf.Node, name: []const u8, properties: std.json.Value) Error!void {
        if (node.mesh != null) return fail(builder.diagnostics, "node '{s}': a reflection probe must be an empty, not a mesh", .{name});
        const world = node.transformWorld();
        var low: [3]f32 = @splat(std.math.inf(f32));
        var high: [3]f32 = @splat(-std.math.inf(f32));
        for (0..8) |corner| {
            const local = [3]f32{ cornerSign(corner, 0), cornerSign(corner, 1), cornerSign(corner, 2) };
            for (0..3) |axis| {
                const v = world[axis] * local[0] + world[4 + axis] * local[1] + world[8 + axis] * local[2] + world[12 + axis];
                low[axis] = @min(low[axis], v);
                high[axis] = @max(high[axis], v);
            }
        }
        const a = gltf.reflectPoint(low);
        const b = gltf.reflectPoint(high);
        const blend_distance = if (properties.object.get(reflection_blend_property)) |value| switch (value) {
            .integer => |n| @as(f32, @floatFromInt(n)),
            .float => |n| @as(f32, @floatCast(n)),
            else => return fail(builder.diagnostics, "node '{s}': '" ++ reflection_blend_property ++ "' must be a number", .{name}),
        } else reflection_blend_default;
        if (!(blend_distance >= 0) or !std.math.isFinite(blend_distance)) {
            return fail(builder.diagnostics, "node '{s}': '" ++ reflection_blend_property ++ "' must be 0 or more", .{name});
        }
        try builder.reflection_probes.append(builder.allocator, .{
            .position = gltf.reflectPoint(world[12..15].*),
            .box_min = .{ .x = @min(a.x, b.x), .y = a.y, .z = a.z },
            .box_max = .{ .x = @max(a.x, b.x), .y = b.y, .z = b.z },
            .blend_distance = blend_distance,
        });
    }

    /// A mesh node of a mover's class: its triangles go in the movers' own
    /// sections, in the space of its origin, away from the baked world.
    fn addMover(builder: *Builder, node: *const cgltf.Node, name: []const u8, kind: format.MoverKind, properties: std.json.Value, extras: []const u8) Error!void {
        const allocator = builder.allocator;
        const mesh = node.mesh orelse return fail(builder.diagnostics, "node '{s}': a mover needs a mesh", .{name});
        const transform: Transform = try .ofNode(node, name, builder.diagnostics);
        const origin = gltf.reflectPoint(node.transformWorld()[12..15].*);
        var mover = try readMover(name, kind, properties, origin, builder.diagnostics);
        mover.name = try builder.string(name);
        mover.properties = try builder.string(extras);
        mover.first_vertex = try builder.count(builder.mover_vertices.items.len);
        mover.first_index = try builder.count(builder.mover_indices.items.len);
        mover.first_surface = try builder.count(builder.mover_surfaces.items.len);
        mover.first_collision_vertex = try builder.count(builder.mover_collision_vertices.items.len);
        mover.first_collision_triangle = try builder.count(builder.mover_collision_triangles.items.len);
        for (mesh.primitives[0..mesh.primitives_count]) |*primitive| {
            try gltf.checkPrimitive(name, primitive, builder.diagnostics);
            const attributes = try gltf.Attributes.find(name, primitive, builder.diagnostics);
            const indices = try gltf.readIndices(allocator, name, primitive, attributes.position.count, builder.diagnostics);
            defer allocator.free(indices);
            if (!transform.mirrored) gltf.reverseWinding(indices);
            const first_vertex = try builder.count(builder.mover_vertices.items.len - mover.first_vertex);
            for (0..attributes.position.count) |i| {
                var vertex = readVertex(attributes, transform, i);
                vertex.position = vertex.position.sub(origin);
                mover.reach = @max(mover.reach, vertex.position.length());
                try builder.mover_vertices.append(allocator, vertex);
                try builder.mover_collision_vertices.append(allocator, vertex.position);
            }
            if (attributes.tangent == null) {
                try tangents.compute(format.Vertex, allocator, builder.mover_vertices.items[mover.first_vertex + first_vertex ..], indices);
            }
            builder.placeUvs(builder.mover_vertices.items[mover.first_vertex + first_vertex ..], primitive);
            try builder.mover_surfaces.append(allocator, .{
                .first_index = try builder.count(builder.mover_indices.items.len - mover.first_index),
                .index_count = try builder.count(indices.len),
                .material = if (materialIndex(builder.data, primitive.material)) |index| @intCast(index) else format.none,
            });
            for (indices) |index| try builder.mover_indices.append(allocator, first_vertex + index);
            for (std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(indices))) |triangle| {
                try builder.mover_collision_triangles.append(allocator, .{ first_vertex + triangle[0], first_vertex + triangle[1], first_vertex + triangle[2] });
            }
        }
        mover.vertex_count = try builder.count(builder.mover_vertices.items.len - mover.first_vertex);
        mover.index_count = try builder.count(builder.mover_indices.items.len - mover.first_index);
        mover.surface_count = try builder.count(builder.mover_surfaces.items.len - mover.first_surface);
        mover.collision_vertex_count = mover.vertex_count;
        mover.collision_triangle_count = mover.index_count / 3;
        if (mover.index_count == 0) return fail(builder.diagnostics, "node '{s}': a mover needs triangles", .{name});
        try builder.movers.append(allocator, mover);
    }

    fn addLight(builder: *Builder, node: *const cgltf.Node, name: []const u8, light: *const cgltf.Light, dynamic: bool) Error!void {
        const world = node.transformWorld();
        // A glTF light shines down its node's -Z.
        const forward: Vec3 = .{ .x = -world[8], .y = -world[9], .z = -world[10] };
        if (forward.lengthSq() == 0) return fail(builder.diagnostics, "node '{s}': its transform scales the light to nothing", .{name});
        if (dynamic and light.type == .directional) return fail(builder.diagnostics, "node '{s}': a sun cannot be '" ++ dynamic_property ++ "' yet; only point and spot lights can", .{name});
        try builder.lights.append(builder.allocator, .{
            .kind = switch (light.type) {
                .point => .point,
                .spot => .spot,
                .directional => .directional,
                .invalid => return fail(builder.diagnostics, "node '{s}': the light has no known type", .{name}),
            },
            .position = gltf.reflectPoint(world[12..15].*),
            .direction = gltf.reflectPoint(.{ forward.x, forward.y, forward.z }).normalized(),
            .color = light.color,
            .intensity = light.intensity / watts_to_lumens,
            .range = light.range,
            .cone_inner = light.spot_inner_cone_angle,
            .cone_outer = light.spot_outer_cone_angle,
            .mode = if (dynamic) .dynamic else .baked,
        });
    }

    fn addPrimitive(builder: *Builder, mesh_name: []const u8, primitive: *const cgltf.Primitive, transform: Transform, properties: Properties) Error!void {
        const allocator = builder.allocator;
        try gltf.checkPrimitive(mesh_name, primitive, builder.diagnostics);
        const attributes = try gltf.Attributes.find(mesh_name, primitive, builder.diagnostics);
        const indices = try gltf.readIndices(allocator, mesh_name, primitive, attributes.position.count, builder.diagnostics);
        defer allocator.free(indices);
        if (!transform.mirrored) gltf.reverseWinding(indices);

        if (!properties.no_render) {
            builder.render_primitives += 1;
            if (attributes.uv2 != null) builder.render_primitives_with_uv2 += 1;
            const source = &builder.sources[materialIndex(builder.data, primitive.material) orelse builder.materials.materials.items.len];
            const first_vertex = try builder.count(source.vertices.items.len);
            for (0..attributes.position.count) |i| try source.vertices.append(allocator, readVertex(attributes, transform, i));
            if (attributes.tangent == null) try tangents.compute(format.Vertex, allocator, source.vertices.items[first_vertex..], indices);
            builder.placeUvs(source.vertices.items[first_vertex..], primitive);
            for (indices) |index| try source.indices.append(allocator, first_vertex + index);
        }
        if (!properties.no_collision) {
            const vertices = if (properties.players_only) &builder.player_collision_vertices else &builder.collision_vertices;
            const collision_triangles = if (properties.players_only) &builder.player_collision_triangles else &builder.collision_triangles;
            const first_vertex = try builder.count(vertices.items.len);
            for (0..attributes.position.count) |i| {
                var position: [3]f32 = undefined;
                _ = attributes.position.readFloat(i, &position);
                try vertices.append(allocator, transform.point(position));
            }
            const triangles = std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(indices));
            for (triangles) |triangle| {
                try collision_triangles.append(allocator, .{ first_vertex + triangle[0], first_vertex + triangle[1], first_vertex + triangle[2] });
                if (!properties.players_only) try builder.collision_materials.append(allocator, if (materialIndex(builder.data, primitive.material)) |index| @intCast(index) else format.none);
            }
        }
    }
};

/// Blender marks every material double-sided unless told otherwise, but a
/// map's collision is one-sided: a drawn back face would hide a flipped
/// wall players walk through. Only masked surfaces, which are thin, keep it.
fn drawsBothSides(material: format.Material) bool {
    return material.double_sided != 0 and material.alpha_mode == .mask;
}

/// Which `cell_size` cube holds a point.
const Cell = [3]i32;

/// `source`'s triangles grouped by the cell holding their centre, as
/// indices into `source.vertices`, in order of each cell's first triangle.
fn splitByCell(allocator: std.mem.Allocator, source: SurfaceSource) error{OutOfMemory}!std.AutoArrayHashMapUnmanaged(Cell, std.ArrayList(u32)) {
    var cells: std.AutoArrayHashMapUnmanaged(Cell, std.ArrayList(u32)) = .empty;
    errdefer {
        for (cells.values()) |*cell| cell.deinit(allocator);
        cells.deinit(allocator);
    }
    const triangles = std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(source.indices.items));
    for (triangles) |triangle| {
        const v = source.vertices.items;
        const centre = v[triangle[0]].position.add(v[triangle[1]].position).add(v[triangle[2]].position).scale(1.0 / 3.0);
        const entry = try cells.getOrPut(allocator, cellOf(centre));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.appendSlice(allocator, &triangle);
    }
    return cells;
}

fn cellOf(point: Vec3) Cell {
    return .{ cellCoordinate(point.x), cellCoordinate(point.y), cellCoordinate(point.z) };
}

fn cellCoordinate(metres: f32) i32 {
    // Far past any real map, and safely inside i32.
    const cell_max = 1e9;
    return @intFromFloat(std.math.clamp(@floor(metres / cell_size), -cell_max, cell_max));
}

/// Copies the vertices `indices` use into `out`, in order of first use,
/// and points `indices` at the copies.
fn compactVertices(allocator: std.mem.Allocator, vertices: []const format.Vertex, indices: []u32, out: *std.ArrayList(format.Vertex)) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    var copies: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer copies.deinit(allocator);
    for (indices) |*index| {
        const entry = try copies.getOrPut(allocator, index.*);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(out.items.len);
            try out.append(allocator, vertices[index.*]);
        }
        index.* = entry.value_ptr.*;
    }
}

/// A mesh node's world transform, already in our frame.
const Transform = struct {
    matrix: Mat4,
    /// Transforms normals: the inverse transpose of `matrix`.
    normal_matrix: Mat4,
    /// Whether it mirrors, which flips which winding faces front.
    mirrored: bool,

    fn ofNode(node: *const cgltf.Node, name: []const u8, diagnostics: *std.Io.Writer) Error!Transform {
        const world = node.transformWorld();
        const matrix = gltf.reflectMatrix(world);
        const inverse = matrix.invert() orelse return fail(diagnostics, "node '{s}': its transform scales it to nothing", .{name});
        const x: Vec3 = .{ .x = world[0], .y = world[1], .z = world[2] };
        const y: Vec3 = .{ .x = world[4], .y = world[5], .z = world[6] };
        const z: Vec3 = .{ .x = world[8], .y = world[9], .z = world[10] };
        return .{ .matrix = matrix, .normal_matrix = inverse.transpose(), .mirrored = x.dot(y.cross(z)) < 0 };
    }

    fn point(transform: Transform, position: [3]f32) Vec3 {
        return transform.matrix.transformPoint(gltf.reflectPoint(position));
    }

    fn normal(transform: Transform, direction: [3]f32) Vec3 {
        return transform.normal_matrix.transformDir(gltf.reflectPoint(direction)).normalized();
    }

    fn tangent(transform: Transform, reflected: [4]f32) [4]f32 {
        const direction = transform.matrix.transformDir(.{ .x = reflected[0], .y = reflected[1], .z = reflected[2] }).normalized();
        return .{ direction.x, direction.y, direction.z, if (transform.mirrored) -reflected[3] else reflected[3] };
    }
};

fn readVertex(attributes: gltf.Attributes, transform: Transform, i: usize) format.Vertex {
    var position: [3]f32 = undefined;
    var normal: [3]f32 = undefined;
    var uv: [2]f32 = @splat(0);
    var uv2: [2]f32 = @splat(0);
    _ = attributes.position.readFloat(i, &position);
    _ = attributes.normal.readFloat(i, &normal);
    if (attributes.uv) |accessor| _ = accessor.readFloat(i, &uv);
    if (attributes.uv2) |accessor| _ = accessor.readFloat(i, &uv2);
    return .{
        .position = transform.point(position),
        .normal = transform.normal(normal),
        .uv = .{ .x = uv[0], .y = uv[1] },
        .lightmap_uv = .{ .x = uv2[0], .y = uv2[1] },
        .tangent = if (attributes.readTangent(i)) |tangent| transform.tangent(tangent) else .{ 1, 0, 0, 1 },
        .color = gltf.colorBytes(attributes.readColor(i)),
    };
}

/// The node's custom properties as JSON, or null when it has none. Free
/// the result with `deinit`.
fn parseExtras(allocator: std.mem.Allocator, name: []const u8, extras: []const u8, diagnostics: *std.Io.Writer) Error!?std.json.Parsed(std.json.Value) {
    if (extras.len == 0) return null;
    return std.json.parseFromSlice(std.json.Value, allocator, extras, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail(diagnostics, "node '{s}': its custom properties are not valid JSON", .{name}),
    };
}

/// A mover's motion from its custom properties, whose names `doc/MAPS.md`
/// lists: `move` and `turn_degrees` are in Blender's axes.
fn readMover(name: []const u8, kind: format.MoverKind, properties: std.json.Value, origin: Vec3, diagnostics: *std.Io.Writer) Error!format.Mover {
    const object = properties.object;
    var mover: format.Mover = .{
        .kind = kind,
        .start = .{ .position = origin },
        .end = .{ .position = origin },
        .wait_seconds = switch (kind) {
            .door => mover_door_wait_seconds,
            .elevator => -1,
            .platform => mover_platform_wait_seconds,
            .breakable => 0,
        },
    };
    if (object.get(mover_move_property)) |value| {
        const blender = try vector3(name, value, diagnostics);
        // Blender's Z is up and its Y points into the screen; glTF's Y is up and its Z out of it.
        mover.end.position = origin.add(gltf.reflectPoint(.{ blender[0], blender[2], -blender[1] }));
    }
    if (object.get(mover_turn_property)) |value| {
        const half_turn = std.math.degreesToRadians(try moverNumber(name, mover_turn_property, value, diagnostics)) / 2;
        mover.end.rotation = gltf.reflectQuat(.{ 0, @sin(half_turn), 0, @cos(half_turn) });
    }
    if (object.get(mover_travel_property)) |value| mover.travel_seconds = try moverNumber(name, mover_travel_property, value, diagnostics);
    if (!(mover.travel_seconds > 0)) return fail(diagnostics, "node '{s}': '" ++ mover_travel_property ++ "' must be above 0", .{name});
    if (object.get(mover_wait_property)) |value| mover.wait_seconds = try moverNumber(name, mover_wait_property, value, diagnostics);
    if (object.get(mover_blocked_property)) |value| {
        const text = if (value == .string) value.string else "";
        mover.blocked = std.meta.stringToEnum(format.MoverBlocked, text) orelse
            return fail(diagnostics, "node '{s}': '" ++ mover_blocked_property ++ "' must be 'reverse' or 'stop'", .{name});
    }
    return mover;
}

fn moverNumber(name: []const u8, key: []const u8, value: std.json.Value, diagnostics: *std.Io.Writer) Error!f32 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| @floatCast(n),
        else => fail(diagnostics, "node '{s}': '{s}' must be a number", .{ name, key }),
    };
}

fn vector3(name: []const u8, value: std.json.Value, diagnostics: *std.Io.Writer) Error![3]f32 {
    if (value != .array or value.array.items.len != 3) return fail(diagnostics, "node '{s}': '" ++ mover_move_property ++ "' must be three numbers", .{name});
    var result: [3]f32 = undefined;
    for (&result, value.array.items) |*axis, item| axis.* = try moverNumber(name, mover_move_property, item, diagnostics);
    return result;
}

/// Reads the properties the importer knows. On a mesh node it warns about
/// any others, which are most likely misspelt.
fn readProperties(name: []const u8, extras: ?std.json.Value, is_mesh: bool, diagnostics: *std.Io.Writer) Error!Properties {
    const value = extras orelse return .{};
    const object = switch (value) {
        .object => |object| object,
        else => return fail(diagnostics, "node '{s}': its custom properties are not a JSON object", .{name}),
    };
    var properties: Properties = .{};
    if (object.get(class_property)) |class| {
        properties.class = switch (class) {
            .string => |text| text,
            else => return fail(diagnostics, "node '{s}': '" ++ class_property ++ "' must be text (a String property)", .{name}),
        };
        return properties;
    }
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, no_collision_property)) {
            properties.no_collision = try flag(name, key, entry.value_ptr.*, diagnostics);
        } else if (std.mem.eql(u8, key, no_render_property)) {
            properties.no_render = try flag(name, key, entry.value_ptr.*, diagnostics);
        } else if (std.mem.eql(u8, key, players_only_property)) {
            properties.players_only = try flag(name, key, entry.value_ptr.*, diagnostics);
        } else if (std.mem.eql(u8, key, dynamic_property)) {
            properties.dynamic = try flag(name, key, entry.value_ptr.*, diagnostics);
        } else if (is_mesh) {
            try diagnostics.print("node '{s}': unknown custom property '{s}' was ignored\n", .{ name, key });
        }
    }
    return properties;
}

/// -1 or 1: the side of the -1..1 cube that `corner` (0 to 7) is on along `axis`.
fn cornerSign(corner: usize, axis: u2) f32 {
    return if ((corner >> axis) & 1 == 0) -1 else 1;
}

/// A checkbox property's state. Blender makes new properties as the number
/// 1.0, so a non-zero number counts as ticked too.
fn flag(name: []const u8, key: []const u8, value: std.json.Value, diagnostics: *std.Io.Writer) Error!bool {
    return switch (value) {
        .bool => |on| on,
        .integer => |number| number != 0,
        .float => |number| number != 0,
        else => fail(diagnostics, "node '{s}': '{s}' must be a checkbox (a Boolean property)", .{ name, key }),
    };
}

/// What the custom properties `extras` of the material `name` say it is made of.
fn readSubstance(builder: *Builder, extras: std.json.Value, name: []const u8) Error!core.material_format.Substance {
    const object = switch (extras) {
        .object => |object| object,
        else => return fail(builder.diagnostics, "material '{s}': its custom properties are not a JSON object", .{name}),
    };
    var substance: core.material_format.Substance = .{};
    if (object.get(substance_property)) |value| switch (value) {
        .string => |text| substance.name = try builder.string(text),
        else => return fail(builder.diagnostics, "material '{s}': '" ++ substance_property ++ "' must be text (a String property)", .{name}),
    };
    if (object.get(warmth_property)) |value| substance.heat.warmth = try numberProperty(warmth_property, value, builder.diagnostics);
    return substance;
}

/// The lighting choices in the scene's custom properties (see
/// `doc/MAPS.md`), with defaults for the ones it lacks. The result's
/// `lightmap_image` is allocated with `allocator`.
const SceneSettings = struct {
    lighting: lighting.Settings = .{},
    acoustics_bake: acoustics_bake.Settings = .{},
};

fn readSceneSettings(allocator: std.mem.Allocator, data: *const cgltf.Data, diagnostics: *std.Io.Writer) Error!SceneSettings {
    var settings: SceneSettings = .{};
    const scene = data.scene orelse (if (data.scenes_count > 0) &data.scenes.?[0] else return settings);
    const parsed = try parseExtras(allocator, "(scene)", std.mem.span(gltf.extrasJson(scene.extras) orelse ""), diagnostics) orelse return settings;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return fail(diagnostics, "the scene's custom properties are not a JSON object", .{}),
    };
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "lighting")) {
            const text = switch (value) {
                .string => |text| text,
                else => return fail(diagnostics, "scene: 'lighting' must be text: bake, external, or none", .{}),
            };
            settings.lighting.mode = std.meta.stringToEnum(lighting.Mode, text) orelse return fail(diagnostics, "scene: 'lighting' must be bake, external, or none, not '{s}'", .{text});
        } else if (std.mem.eql(u8, key, "lightmap_image")) {
            const text = switch (value) {
                .string => |text| text,
                else => return fail(diagnostics, "scene: 'lightmap_image' must be text (a path beside the glTF)", .{}),
            };
            if (settings.lighting.lightmap_image) |old| allocator.free(old);
            settings.lighting.lightmap_image = try allocator.dupe(u8, text);
        } else if (std.mem.eql(u8, key, "sky_color")) {
            settings.lighting.sky_color = try colorProperty(key, value, diagnostics);
        } else if (std.mem.eql(u8, key, "sky_light")) {
            const text = switch (value) {
                .string => |text| text,
                else => return fail(diagnostics, "scene: 'sky_light' must be text: live or baked", .{}),
            };
            settings.lighting.sky.light = std.meta.stringToEnum(core.map_format.SkyLight, text) orelse return fail(diagnostics, "scene: 'sky_light' must be live or baked, not '{s}'", .{text});
        } else if (std.mem.eql(u8, key, "sky_haze")) {
            const haze = try numberProperty(key, value, diagnostics);
            if (!(haze >= 0) or !std.math.isFinite(haze)) return fail(diagnostics, "scene: 'sky_haze' must be 0 or more", .{});
            settings.lighting.sky.haze = haze;
        } else if (std.mem.eql(u8, key, "sky_ground_color")) {
            settings.lighting.sky.ground_albedo = try colorProperty(key, value, diagnostics);
        } else if (std.mem.eql(u8, key, "lightmap_texel_size")) {
            settings.lighting.texel_size = try positiveProperty(key, value, diagnostics);
        } else if (std.mem.eql(u8, key, "light_probe_spacing")) {
            settings.lighting.probes.spacing = try positiveProperty(key, value, diagnostics);
        } else if (std.mem.eql(u8, key, "sound_bake")) {
            const text = switch (value) {
                .string => |text| text,
                else => return fail(diagnostics, "scene: 'sound_bake' must be text: bake or none", .{}),
            };
            settings.acoustics_bake.mode = std.meta.stringToEnum(acoustics_bake.Mode, text) orelse return fail(diagnostics, "scene: 'sound_bake' must be bake or none, not '{s}'", .{text});
        } else if (std.mem.eql(u8, key, "sound_probe_spacing")) {
            settings.acoustics_bake.params.probe_spacing = try positiveProperty(key, value, diagnostics);
        } else if (std.mem.eql(u8, key, "sound_probe_height")) {
            settings.acoustics_bake.params.probe_height = try positiveProperty(key, value, diagnostics);
        } else if (std.mem.eql(u8, key, "lightmap_bounces")) {
            settings.lighting.bake.bounces = std.math.cast(u8, @as(i64, @intFromFloat(try numberProperty(key, value, diagnostics)))) orelse
                return fail(diagnostics, "scene: 'lightmap_bounces' must be 0 to 255", .{});
        } else if (value != .object) {
            // Groups of properties (objects) are Blender add-ons' scene settings, not misspellings.
            try diagnostics.print("scene: unknown custom property '{s}' was ignored\n", .{key});
        }
    }
    return settings;
}

fn numberProperty(key: []const u8, value: std.json.Value, diagnostics: *std.Io.Writer) Error!f32 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| @floatCast(n),
        else => fail(diagnostics, "custom property '{s}' must be a number", .{key}),
    };
}

fn positiveProperty(key: []const u8, value: std.json.Value, diagnostics: *std.Io.Writer) Error!f32 {
    const n = try numberProperty(key, value, diagnostics);
    if (!(n > 0) or !std.math.isFinite(n)) return fail(diagnostics, "scene: '{s}' must be above 0", .{key});
    return n;
}

/// A linear RGB colour: a Float Array property of three values, 0 or more.
fn colorProperty(key: []const u8, value: std.json.Value, diagnostics: *std.Io.Writer) Error![3]f32 {
    const items = switch (value) {
        .array => |array| array.items,
        else => return fail(diagnostics, "scene: '{s}' must be three numbers (a Float Array of 3)", .{key}),
    };
    if (items.len != 3) return fail(diagnostics, "scene: '{s}' must be three numbers (a Float Array of 3)", .{key});
    var rgb: [3]f32 = undefined;
    for (&rgb, items) |*channel, item| {
        channel.* = try numberProperty(key, item, diagnostics);
        if (!(channel.* >= 0) or !std.math.isFinite(channel.*)) return fail(diagnostics, "scene: '{s}' must not be negative", .{key});
    }
    return rgb;
}

fn materialIndex(data: *const cgltf.Data, material: ?*cgltf.Material) ?usize {
    return indexOf(cgltf.Material, slice(cgltf.Material, data.materials, data.materials_count), material orelse return null);
}

/// A linear colour channel as an sRGB-encoded byte.
const testing = std.testing;

/// A glTF whose one mesh is a triangle facing +Z, `(0,0,0) (1,0,0) (0,1,0)`,
/// coloured linear `(0.2, 0, 1)`, with `nodes` as its node list. Non-empty
/// `images` (a JSON list) gives its material a base colour texture of the first.
fn testGltf(allocator: std.mem.Allocator, nodes: []const u8, images: []const u8) ![]u8 {
    return testGltfWithRoot(allocator, nodes, images, "");
}

/// Like `testGltf`, with `root` (top-level members, each followed by a
/// comma) added to the glTF's top level.
fn testGltfWithRoot(allocator: std.mem.Allocator, nodes: []const u8, images: []const u8, root: []const u8) ![]u8 {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    const w = &buffer.writer;
    const floats = struct {
        fn write(writer: *std.Io.Writer, values: []const f32) !void {
            for (values) |v| try writer.writeInt(u32, @bitCast(v), .little);
        }
    }.write;
    try floats(w, &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }); // 0: positions
    try floats(w, &.{ 0, 0, 1, 0, 0, 1, 0, 0, 1 }); // 36: normals
    try floats(w, &.{ 0.2, 0, 1, 0.2, 0, 1, 0.2, 0, 1 }); // 72: colours
    for ([_]u16{ 0, 1, 2, 0 }) |index| try w.writeInt(u16, index, .little); // 108: indices + padding
    const bin = buffer.written();

    const encoder = std.base64.standard.Encoder;
    const base64 = try allocator.alloc(u8, encoder.calcSize(bin.len));
    defer allocator.free(base64);
    _ = encoder.encode(base64, bin);

    const texture = if (images.len == 0) "" else ",\"baseColorTexture\":{\"index\":0}";
    const textures = if (images.len == 0) "" else "\"textures\":[{\"source\":0}],\"images\":";
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},
        \\"buffers":[{{"byteLength":{d},"uri":"data:application/octet-stream;base64,{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":{d}}}],
        \\"accessors":[
        \\ {{"bufferView":0,"byteOffset":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}},
        \\ {{"bufferView":0,"byteOffset":36,"componentType":5126,"count":3,"type":"VEC3"}},
        \\ {{"bufferView":0,"byteOffset":72,"componentType":5126,"count":3,"type":"VEC3"}},
        \\ {{"bufferView":0,"byteOffset":108,"componentType":5123,"count":3,"type":"SCALAR"}}],
        \\"materials":[{{"name":"paint","pbrMetallicRoughness":{{"baseColorFactor":[1,0.5,0.25,1]{s}}}}}],
        \\"meshes":[{{"name":"tri","primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1,"COLOR_0":2}},"indices":3,"material":0}}]}}],
        \\{s}{s}{s}{s}
        \\"nodes":[{s}]}}
    , .{ bin.len, base64, bin.len, texture, textures, images, if (images.len == 0) "" else ",", root, nodes });
}

fn importTestMap(nodes: []const u8, diagnostics: *std.Io.Writer.Allocating) !Map {
    const text = try testGltf(testing.allocator, nodes, "");
    defer testing.allocator.free(text);
    var imported = importBytes(testing.allocator, text, null, &diagnostics.writer) catch |err| {
        std.debug.print("{s}", .{diagnostics.written()});
        return err;
    };
    imported.images.deinit(testing.allocator);
    return imported.map;
}

/// Fails unless every triangle of `map`'s render mesh winds to face its vertices' normal.
fn expectFacesOut(map: Map) !void {
    var i: usize = 0;
    while (i < map.indices.len) : (i += 3) {
        const a = map.vertices[map.indices[i]];
        const b = map.vertices[map.indices[i + 1]];
        const c = map.vertices[map.indices[i + 2]];
        const face = b.position.sub(a.position).cross(c.position.sub(a.position)).normalized();
        try testing.expectApproxEqAbs(@as(f32, 1), face.dot(a.normal), 1e-5);
    }
}

fn expectVec3(expected: Vec3, actual: Vec3) !void {
    try testing.expectApproxEqAbs(expected.x, actual.x, 1e-5);
    try testing.expectApproxEqAbs(expected.y, actual.y, 1e-5);
    try testing.expectApproxEqAbs(expected.z, actual.z, 1e-5);
}

test "a mesh node of a mover's class leaves the world and moves in its own space" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map = try importTestMap(
        \\{"name":"floor","mesh":0},
        \\{"name":"lift","mesh":0,"translation":[1,2,3],"extras":{"class":"elevator","move":[0,0,4],"travel_seconds":2,"blocked":"stop","health":250}},
        \\{"name":"gate","mesh":0,"extras":{"class":"door","turn_degrees":90}}
    , &diagnostics);
    defer map.deinit(testing.allocator);

    try testing.expectEqual(1, map.collision_triangles.len);
    try testing.expectEqual(2, map.movers.len);
    const lift = map.movers[0];
    try testing.expectEqual(.elevator, lift.kind);
    try testing.expectEqual(.stop, lift.blocked);
    try testing.expectEqualStrings("lift", map.string(lift.name));
    try expectVec3(.{ .x = -1, .y = 2, .z = 3 }, lift.start.position);
    try expectVec3(.{ .x = -1, .y = 6, .z = 3 }, lift.end.position);
    try testing.expectEqual(2, lift.travel_seconds);
    try testing.expect(lift.wait_seconds < 0);
    try testing.expectEqual(3, lift.collision_vertex_count);
    try testing.expectEqual(1, lift.collision_triangle_count);
    try testing.expectEqual(3, lift.index_count);
    try testing.expect(lift.reach > 0);
    const local = map.mover_collision_vertices[lift.first_collision_vertex];
    try expectVec3(gltf.reflectPoint(.{ 0, 0, 0 }), map.collision_vertices[0].sub(local));

    try testing.expect(std.mem.indexOf(u8, map.string(lift.properties), "\"health\":250") != null);

    try testing.expectEqual(1, lift.surface_count);
    const lift_surface = map.mover_surfaces[lift.first_surface];
    try testing.expectEqual(0, lift_surface.first_index);
    try testing.expectEqual(lift.index_count, lift_surface.index_count);
    try testing.expectEqual(0, lift_surface.material);

    const gate = map.movers[1];
    try testing.expectEqual(mover_door_wait_seconds, gate.wait_seconds);
    try testing.expectEqual(3, gate.first_vertex);
    // Blender's +90 deg about Z takes its +X to its +Y: our -X to our -Z.
    try expectVec3(.{ .x = 0, .y = 0, .z = -1 }, gate.end.rotation.rotate(.{ .x = -1, .y = 0, .z = 0 }));
    try testing.expect(format.validate(map));
}

/// `importTestMap` of one triangle, with `extras` on its material.
fn importWithMaterialExtras(extras: []const u8, diagnostics: *std.Io.Writer.Allocating) !Map {
    const text = try testGltf(testing.allocator, "{\"name\":\"tri\",\"mesh\":0}", "");
    defer testing.allocator.free(text);
    const replacement = try std.fmt.allocPrint(testing.allocator, "\"name\":\"paint\",\"extras\":{s},", .{extras});
    defer testing.allocator.free(replacement);
    const edited = try std.mem.replaceOwned(u8, testing.allocator, text, "\"name\":\"paint\",", replacement);
    defer testing.allocator.free(edited);
    var imported = try importBytes(testing.allocator, edited, null, &diagnostics.writer);
    imported.images.deinit(testing.allocator);
    return imported.map;
}

test "a material's properties say what it is made of, and its triangles keep it" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map = try importWithMaterialExtras("{\"substance\":\"oak\",\"warmth\":12.5,\"no_overlays\":1.0}", &diagnostics);
    defer map.deinit(testing.allocator);
    try testing.expectEqualStrings("oak", map.string(map.materials[0].substance.name));
    try testing.expectEqual(12.5, map.materials[0].substance.heat.warmth);
    try testing.expectEqual(1, map.materials[0].no_overlays);
    try testing.expectEqualSlices(u32, &.{0}, map.collision_materials);
}

test "a substance that is not text is refused" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    try testing.expectError(error.InvalidGltf, importWithMaterialExtras("{\"substance\":1.0}", &diagnostics));
}

test "only masked map materials stay double-sided" {
    try testing.expect(drawsBothSides(.{ .double_sided = 1, .alpha_mode = .mask }));
    try testing.expect(!drawsBothSides(.{ .double_sided = 1 }));
    try testing.expect(!drawsBothSides(.{ .alpha_mode = .mask }));
}

test "a mover without a mesh or with a bad blocked property is refused" {
    const bad_nodes = [_][]const u8{
        \\{"name":"floor","mesh":0},{"name":"lift","extras":{"class":"elevator"}}
        ,
        \\{"name":"floor","mesh":0},{"name":"lift","mesh":0,"extras":{"class":"door","blocked":"explode"}}
    };
    for (bad_nodes) |nodes| {
        var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
        defer diagnostics.deinit();
        const text = try testGltf(testing.allocator, nodes, "");
        defer testing.allocator.free(text);
        try testing.expectError(error.InvalidGltf, importBytes(testing.allocator, text, null, &diagnostics.writer));
    }
}

test "a mesh node's world transform is baked in and reflected" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    // The parent turns 90 deg about glTF +Y; the child moves along it.
    var map = try importTestMap(
        \\{"name":"parent","rotation":[0,0.7071068,0,0.7071068],"children":[1]},
        \\{"name":"child","mesh":0,"translation":[0,0,1]}
    , &diagnostics);
    defer map.deinit(testing.allocator);

    // glTF (1,0,0) turns to (0,0,-1), moves by the turned (1,0,0), and reflects.
    try testing.expectEqual(3, map.vertices.len);
    var found_b = false;
    for (map.vertices) |vertex| {
        try expectVec3(.{ .x = -1, .y = 0, .z = 0 }, vertex.normal);
        if (@abs(vertex.position.z - -1) < 1e-5) {
            try expectVec3(.{ .x = -1, .y = 0, .z = -1 }, vertex.position);
            found_b = true;
        }
    }
    try testing.expect(found_b);
    try expectFacesOut(map);
    try testing.expectEqual(3, map.collision_vertices.len);
    try testing.expectEqual(1, map.collision_triangles.len);
    try testing.expectEqualStrings("", diagnostics.written());
}

test "a mirrored node still faces out" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map = try importTestMap(
        \\{"name":"mirror","mesh":0,"scale":[-1,1,1]}
    , &diagnostics);
    defer map.deinit(testing.allocator);
    try expectFacesOut(map);
    for (map.vertices) |vertex| try expectVec3(.{ .x = 0, .y = 0, .z = 1 }, vertex.normal);
    const t = map.collision_triangles[0];
    const p = map.collision_vertices;
    const face = p[t[1]].sub(p[t[0]]).cross(p[t[2]].sub(p[t[0]]));
    try testing.expect(face.z > 0);
}

test "meshes sharing a material become one surface, and collision vertices are welded" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map = try importTestMap(
        \\{"name":"a","mesh":0},{"name":"b","mesh":0}
    , &diagnostics);
    defer map.deinit(testing.allocator);
    try testing.expectEqual(1, map.surfaces.len);
    try testing.expectEqual(6, map.surfaces[0].index_count);
    try testing.expectEqual(0, map.surfaces[0].material);
    try testing.expectEqualStrings("paint", map.string(map.materials[0].name));
    try testing.expectEqual([3]f32{ 1, 0.5, 0.25 }, map.materials[0].base_color.value);
    try testing.expectEqual(3, map.collision_vertices.len);
    try testing.expectEqual(2, map.collision_triangles.len);
}

test "vertex colours are stored as sRGB bytes" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map = try importTestMap(
        \\{"name":"tri","mesh":0}
    , &diagnostics);
    defer map.deinit(testing.allocator);
    for (map.vertices) |vertex| try testing.expectEqual([4]u8{ 124, 0, 255, 255 }, vertex.color);
}

test "no_collision and no_render split the render and collision meshes" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    // Blender makes a new property as the number 1.0 until its type is changed.
    var map = try importTestMap(
        \\{"name":"grass","mesh":0,"translation":[5,0,0],"extras":{"no_collision":1.0}},
        \\{"name":"clip","mesh":0,"extras":{"no_render":true}},
        \\{"name":"wall","mesh":0,"translation":[-9,0,0],"extras":{"no_render":false}}
    , &diagnostics);
    defer map.deinit(testing.allocator);

    // After reflection the grass spans X -6 to -5, the clip -1 to 0, and the wall 8 to 9.
    try testing.expectEqual(6, map.indices.len);
    for (map.vertices) |vertex| try testing.expect(vertex.position.x < -4 or vertex.position.x > 7);
    try testing.expectEqual(2, map.collision_triangles.len);
    for (map.collision_vertices) |position| try testing.expect(position.x > -2);
}

test "players_only keeps a mesh out of what stops everything else" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map = try importTestMap(
        \\{"name":"wall","mesh":0},
        \\{"name":"clip","mesh":0,"translation":[5,0,0],"extras":{"no_render":true,"players_only":true}}
    , &diagnostics);
    defer map.deinit(testing.allocator);

    // After reflection the wall spans X -1 to 0 and the clip -6 to -5.
    try testing.expectEqual(map.collision_triangles.len, map.collision_materials.len);
    for (map.collision_vertices) |position| try testing.expect(position.x > -2);
    try testing.expectEqual(1, map.player_collision_triangles.len);
    for (map.player_collision_vertices) |position| try testing.expect(position.x < -4);
    for (map.vertices) |vertex| try testing.expect(vertex.position.x > -2);
}

test "a node with a class is an entity, facing and placed through its parents" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map = try importTestMap(
        \\{"name":"floor","mesh":0},
        \\{"name":"turn","rotation":[0,0.7071068,0,0.7071068],"children":[2]},
        \\{"name":"spawn","translation":[0,6,1],"extras":{"class":"player_spawn","team":"red"}}
    , &diagnostics);
    defer map.deinit(testing.allocator);

    try testing.expectEqual(1, map.entities.len);
    const entity = map.entities[0];
    try testing.expectEqualStrings("player_spawn", map.string(entity.class));
    try testing.expectEqualStrings("{\"class\":\"player_spawn\",\"team\":\"red\"}", map.string(entity.properties));
    // glTF +Z turned 90 deg about +Y is glTF +X, which is our -X.
    try expectVec3(.{ .x = -1, .y = 6, .z = 0 }, entity.position);
    try expectVec3(.{ .x = -1, .y = 0, .z = 0 }, entity.rotation.rotate(.{ .x = 0, .y = 0, .z = 1 }));
}

test "an empty of the reflection probe class places a probe with its scaled cube as the box" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map = try importTestMap(
        \\{"name":"floor","mesh":0},
        \\{"name":"hall","translation":[2,3,0],"scale":[4,3,2],"extras":{"class":"reflection_probe","blend_distance":0.5}}
    , &diagnostics);
    defer map.deinit(testing.allocator);

    try testing.expectEqual(0, map.entities.len);
    try testing.expectEqual(1, map.reflection_probes.len);
    const probe = map.reflection_probes[0];
    try expectVec3(.{ .x = -2, .y = 3, .z = 0 }, probe.position);
    try expectVec3(.{ .x = -6, .y = 0, .z = -2 }, probe.box_min);
    try expectVec3(.{ .x = 2, .y = 6, .z = 2 }, probe.box_max);
    try testing.expectEqual(0.5, probe.blend_distance);
}

test "a reflection probe on a mesh or with a negative blend distance is refused" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    try testing.expectError(error.InvalidGltf, importTestMap(
        \\{"name":"floor","mesh":0},
        \\{"name":"probe","mesh":0,"extras":{"class":"reflection_probe"}}
    , &diagnostics));
    try testing.expectError(error.InvalidGltf, importTestMap(
        \\{"name":"floor","mesh":0},
        \\{"name":"probe","extras":{"class":"reflection_probe","blend_distance":-1}}
    , &diagnostics));
}

test "misused custom properties are refused or warned about" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map = try importTestMap(
        \\{"name":"wall","mesh":0,"extras":{"nocollision":true}}
    , &diagnostics);
    map.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, diagnostics.written(), "unknown custom property 'nocollision'") != null);

    for ([_][]const u8{
        \\{"name":"wall","mesh":0,"extras":{"no_render":"yes"}}
        ,
        \\{"name":"spawn","extras":{"class":7}},{"name":"floor","mesh":0}
    }) |nodes| {
        diagnostics.clearRetainingCapacity();
        const text = try testGltf(testing.allocator, nodes, "");
        defer testing.allocator.free(text);
        try testing.expectError(error.InvalidGltf, importBytes(testing.allocator, text, null, &diagnostics.writer));
        try testing.expect(std.mem.indexOf(u8, diagnostics.written(), "must be") != null);
    }
}

test "a map without collision is refused" {
    const text = try testGltf(testing.allocator,
        \\{"name":"grass","mesh":0,"extras":{"no_collision":true}}
    , "");
    defer testing.allocator.free(text);
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    try testing.expectError(error.InvalidGltf, importBytes(testing.allocator, text, null, &diagnostics.writer));
}

test "an imported map encodes and decodes" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map = try importTestMap(
        \\{"name":"tri","mesh":0},{"name":"spawn","extras":{"class":"player_spawn"}}
    , &diagnostics);
    defer map.deinit(testing.allocator);
    const bytes = try format.encode(testing.allocator, map);
    defer testing.allocator.free(bytes);
    var decoded = try format.decode(testing.allocator, bytes);
    defer decoded.deinit(testing.allocator);
    try testing.expectEqual(map.vertices.len, decoded.vertices.len);
    try testing.expectEqual(1, decoded.entities.len);
}

test "triangles are split into surfaces by cell, none lost or repeated" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    // After reflection a and b lie in X -3 to 0, one cell; c in -21 to -20,
    // the next; d spans -16.8 to -15.8, across the border at -16, with its
    // centre in c's cell.
    var map = try importTestMap(
        \\{"name":"a","mesh":0},{"name":"b","mesh":0,"translation":[2,0,0]},
        \\{"name":"c","mesh":0,"translation":[20,0,0]},{"name":"d","mesh":0,"translation":[15.8,0,0]}
    , &diagnostics);
    defer map.deinit(testing.allocator);
    try testing.expectEqual(2, map.surfaces.len);
    try testing.expectEqual(12, map.indices.len);
    var first: usize = 0;
    for (map.surfaces) |surface| {
        try testing.expectEqual(first, surface.first_index);
        try testing.expectEqual(6, surface.index_count);
        try testing.expectEqual(0, surface.material);
        const near_origin = map.vertices[map.indices[first]].position.x >= -3;
        for (map.indices[first..][0..surface.index_count]) |index| {
            const x = map.vertices[index].position.x;
            try testing.expect(if (near_origin) x >= -3 else (x <= -15.8 + 1e-5 and x >= -21));
        }
        first += surface.index_count;
    }
    try expectFacesOut(map);
}

test "a material's embedded or file image is collected" {
    for ([_]struct { images: []const u8, stem: []const u8, source: std.meta.Tag(material_textures.Source) }{
        .{ .images = "[{\"name\":\"Brick wall\",\"bufferView\":0,\"mimeType\":\"image/png\"}]", .stem = "Brick wall", .source = .embedded },
        .{ .images = "[{\"uri\":\"tex/My%20Floor.png\"}]", .stem = "My Floor", .source = .file },
    }) |case| {
        const text = try testGltf(testing.allocator,
            \\{"name":"tri","mesh":0}
        , case.images);
        defer testing.allocator.free(text);
        var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
        defer diagnostics.deinit();
        var imported = try importBytes(testing.allocator, text, null, &diagnostics.writer);
        defer imported.deinit(testing.allocator);
        try testing.expectEqual(0, imported.map.materials[0].base_color.texture);
        try testing.expectEqual(1, imported.map.textures.len);
        try testing.expectEqual(1, imported.images.images.len);
        try testing.expectEqualStrings(case.stem, imported.images.images[0].stem);
        try testing.expectEqual(case.source, std.meta.activeTag(imported.images.images[0].source));
    }
}

test "a material's placement of its images moves the world's and movers' UVs" {
    const text = try testGltf(testing.allocator,
        \\{"name":"tri","mesh":0},{"name":"door","mesh":0,"extras":{"class":"door"}}
    , "[{\"uri\":\"a.png\"}]");
    defer testing.allocator.free(text);
    const placed = try std.mem.replaceOwned(u8, testing.allocator, text, "\"baseColorTexture\":{\"index\":0", "\"baseColorTexture\":{\"index\":0,\"extensions\":{\"KHR_texture_transform\":{\"offset\":[8,4]}}");
    defer testing.allocator.free(placed);
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var imported = try importBytes(testing.allocator, placed, null, &diagnostics.writer);
    defer imported.deinit(testing.allocator);
    for ([_][]const format.Vertex{ imported.map.vertices, imported.map.mover_vertices }) |vertices| {
        try testing.expect(vertices.len > 0);
        for (vertices) |vertex| try testing.expect(vertex.uv.x >= 7 and vertex.uv.y >= 3);
    }
}

test "lights are reflected into our frame and converted from Blender's units" {
    const root =
        \\"extensionsUsed":["KHR_lights_punctual"],
        \\"extensions":{"KHR_lights_punctual":{"lights":[
        \\ {"type":"point","intensity":683,"color":[1,0.5,0.25],"range":7},
        \\ {"type":"directional","intensity":1366}]}},
    ;
    const nodes =
        \\{"mesh":0},
        \\{"translation":[1,2,3],"extensions":{"KHR_lights_punctual":{"light":0}},"extras":{"dynamic":1.0}},
        \\{"rotation":[0,0.70710678,0,0.70710678],"extensions":{"KHR_lights_punctual":{"light":1}}}
    ;
    const text = try testGltfWithRoot(testing.allocator, nodes, "", root);
    defer testing.allocator.free(text);
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var imported = try importBytes(testing.allocator, text, null, &diagnostics.writer);
    defer imported.deinit(testing.allocator);
    try testing.expectEqualStrings("", diagnostics.written());

    const lights = imported.map.lights;
    try testing.expectEqual(2, lights.len);
    try testing.expectEqual(format.LightKind.point, lights[0].kind);
    try expectVec3(.{ .x = -1, .y = 2, .z = 3 }, lights[0].position);
    try testing.expectEqual([3]f32{ 1, 0.5, 0.25 }, lights[0].color);
    try testing.expectApproxEqAbs(@as(f32, 1), lights[0].intensity, 1e-6);
    try testing.expectEqual(@as(f32, 7), lights[0].range);
    try testing.expectEqual(format.LightMode.dynamic, lights[0].mode);
    try testing.expectEqual(format.LightMode.baked, lights[1].mode);
    // Turned 90 deg about +Y, a glTF light's -Z points along glTF's -X: our +X.
    try testing.expectEqual(format.LightKind.directional, lights[1].kind);
    try expectVec3(.{ .x = 1, .y = 0, .z = 0 }, lights[1].direction);
    try testing.expectApproxEqAbs(@as(f32, 2), lights[1].intensity, 1e-6);
}

test "a sun cannot be dynamic" {
    const root =
        \\"extensionsUsed":["KHR_lights_punctual"],
        \\"extensions":{"KHR_lights_punctual":{"lights":[{"type":"directional","intensity":683}]}},
    ;
    const nodes =
        \\{"mesh":0},
        \\{"extensions":{"KHR_lights_punctual":{"light":0}},"extras":{"dynamic":true}}
    ;
    const text = try testGltfWithRoot(testing.allocator, nodes, "", root);
    defer testing.allocator.free(text);
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    try testing.expectError(error.InvalidGltf, importBytes(testing.allocator, text, null, &diagnostics.writer));
}

test "the scene's custom properties choose the lighting" {
    const scene =
        \\"scenes":[{"nodes":[0],"extras":{"lighting":"external","lightmap_image":"baked.hdr","sky_color":[0.1,0.2,0.3],
        \\ "lightmap_texel_size":0.5,"lightmap_bounces":3,"some_addon":{"setting":1}}}],"scene":0,
    ;
    const text = try testGltfWithRoot(testing.allocator, "{\"mesh\":0}", "", scene);
    defer testing.allocator.free(text);
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var imported = try importBytes(testing.allocator, text, null, &diagnostics.writer);
    defer imported.deinit(testing.allocator);
    try testing.expectEqualStrings("", diagnostics.written());
    const settings = imported.lighting;
    try testing.expectEqual(lighting.Mode.external, settings.mode);
    try testing.expectEqualStrings("baked.hdr", settings.lightmap_image.?);
    try testing.expectEqual([3]f32{ 0.1, 0.2, 0.3 }, settings.sky_color);
    try testing.expectEqual(@as(f32, 0.5), settings.texel_size);
    try testing.expectEqual(@as(u8, 3), settings.bake.bounces);
    try testing.expect(!imported.has_lightmap_uvs);

    const bad = [_][]const u8{
        \\"scenes":[{"nodes":[0],"extras":{"lighting":"sunny"}}],"scene":0,
        ,
        \\"scenes":[{"nodes":[0],"extras":{"sky_color":[1,1]}}],"scene":0,
        ,
        \\"scenes":[{"nodes":[0],"extras":{"lightmap_texel_size":0}}],"scene":0,
        ,
    };
    for (bad) |root| {
        const bad_text = try testGltfWithRoot(testing.allocator, "{\"mesh\":0}", "", root);
        defer testing.allocator.free(bad_text);
        diagnostics.clearRetainingCapacity();
        try testing.expectError(error.InvalidGltf, importBytes(testing.allocator, bad_text, null, &diagnostics.writer));
    }
}
