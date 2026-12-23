//! Where each of a glTF's materials is described: in MaterialX, carried in
//! the glTF or beside it, or else by glTF's own material.

const std = @import("std");
const core = @import("core");
const gltf = @import("gltf.zig");
const gltf_material = @import("gltf_material.zig");
const glass_detail = @import("glass_detail.zig");
const material_properties = @import("material_properties.zig");
const material_textures = @import("material_textures.zig");
const materialx = @import("materialx.zig");
const MaterialList = @import("MaterialList.zig");
const cgltf = gltf.cgltf;
const Error = gltf.Error;

/// File extension of the document beside a glTF, which shares its name.
pub const document_extension = ".mtlx";

/// The custom property asking for a material's relief to shadow itself.
const relief_shadows_property = "relief_shadows";

/// A material's extension holding the MaterialX it was made as.
pub const extension_name = "OUSIA_materials_materialx";
const extension_version = 1;

/// The extension's JSON.
const Extension = struct {
    version: u32,
    /// A MaterialX document.
    document: []const u8,
    /// The images it names.
    images: []const materialx.ImageFiles.Embedded = &.{},
};

/// Describes materials one at a time; free with `deinit`.
pub const MaterialSource = struct {
    arena: std.heap.ArenaAllocator,
    collector: *material_textures.Collector,
    /// The document beside the glTF.
    beside: ?materialx.Document = null,
    /// How many materials were found in `beside`.
    beside_count: usize = 0,

    /// `beside` is the text of the document beside the glTF, if there is one.
    pub fn init(allocator: std.mem.Allocator, collector: *material_textures.Collector, beside: ?[]const u8) Error!MaterialSource {
        var source: MaterialSource = .{ .arena = .init(allocator), .collector = collector };
        errdefer source.arena.deinit();
        if (beside) |text| source.beside = try .parse(source.arena.allocator(), text, document_extension ++ " file", .beside, collector.diagnostics);
        return source;
    }

    pub fn deinit(source: *MaterialSource) void {
        source.arena.deinit();
    }

    /// `material` as OpenPBR, without its name.
    pub fn describe(source: *MaterialSource, material: *const cgltf.Material) Error!MaterialList.Description {
        const name = std.mem.span(material.name orelse "");
        const diagnostics = source.collector.diagnostics;
        const carried = try source.carriedDocument(material, name);
        const beside_element = if (source.beside) |*document| document.find(name) else null;
        var description = if (carried) |*document| carried: {
            if (beside_element != null) return gltf.fail(diagnostics, "material '{s}' is both in the " ++ document_extension ++ " file and in the glTF's own MaterialX; remove one", .{name});
            const element = document.only() orelse document.find(name) orelse return gltf.fail(diagnostics, "material '{s}': its MaterialX has no material of its name", .{name});
            break :carried try materialx.read(document, element, name, source.collector);
        } else if (beside_element) |element| beside: {
            source.beside_count += 1;
            break :beside try materialx.read(&source.beside.?, element, name, source.collector);
        } else try gltf_material.convert(source.collector, material);
        description.material.double_sided = gltf_material.sides(material);
        const properties = try material_properties.parse(source.arena.allocator(), name, std.mem.span(gltf.extrasJson(material.extras) orelse ""), diagnostics);
        description.transmission.glass_detail = try glass_detail.read(name, properties, diagnostics);
        if (try material_properties.flag(properties, name, relief_shadows_property, diagnostics)) try addHorizons(&description, name, diagnostics);
        return description;
    }

    /// Has the horizons of `description`'s normal map made, or warns why there are none.
    fn addHorizons(description: *MaterialList.Description, name: []const u8, diagnostics: *std.Io.Writer) Error!void {
        const material = &description.material;
        const problem = if (material.geometry_normal.texture == core.material_format.none)
            "it has no normal map"
        else if (description.transmission.weight.used() or material.alpha_mode == .blend)
            "it is transparent"
        else if (description.subsurface.weight.used())
            "it has a subsurface"
        else {
            material.horizons_even.texture = material.geometry_normal.texture;
            material.horizons_odd.texture = material.geometry_normal.texture;
            return;
        };
        try diagnostics.print("material '{s}': '" ++ relief_shadows_property ++ "' is ignored, as {s}\n", .{ name, problem });
    }

    /// Gives `list` a texture, without a path, for each image collected, and
    /// warns about a document nothing used.
    pub fn finish(source: *MaterialSource, list: *MaterialList) Error!void {
        if (source.beside != null and source.beside_count == 0) {
            try source.collector.diagnostics.print("the " ++ document_extension ++ " file has no material named like one of the glTF's\n", .{});
        }
        for (source.collector.uses.items) |use| {
            try list.textures.append(source.collector.allocator, .{ .wrap_u = use.wrap_u, .wrap_v = use.wrap_v });
        }
    }

    fn carriedDocument(source: *MaterialSource, material: *const cgltf.Material, name: []const u8) Error!?materialx.Document {
        const arena = source.arena.allocator();
        const diagnostics = source.collector.diagnostics;
        for (gltf.slice(cgltf.Extension, material.extensions, material.extensions_count)) |extension| {
            if (!std.mem.eql(u8, std.mem.span(extension.name orelse continue), extension_name)) continue;
            const json = std.mem.span(extension.data orelse "");
            const parsed = std.json.parseFromSliceLeaky(Extension, arena, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return gltf.fail(diagnostics, "material '{s}': its " ++ extension_name ++ " cannot be read: {t}", .{ name, err }),
            };
            if (parsed.version != extension_version) return gltf.unsupported(diagnostics, "material '{s}': its " ++ extension_name ++ " is version {d}, not {d}; export it again", .{ name, parsed.version, extension_version });
            return try .parse(arena, parsed.document, "the glTF's MaterialX", .{ .embedded = parsed.images }, diagnostics);
        }
        return null;
    }
};

const testing = std.testing;

const TestSource = struct {
    data: *cgltf.Data,
    diagnostics: std.Io.Writer.Allocating,
    collector: material_textures.Collector,
    source: MaterialSource,

    fn init(test_source: *TestSource, material: []const u8, beside: ?[]const u8) !void {
        const text = try std.mem.concat(testing.allocator, u8, &.{ "{\"asset\":{\"version\":\"2.0\"},\"images\":[{\"uri\":\"a.png\"},{\"uri\":\"b.png\"}],\"materials\":[", material, "]}" });
        defer testing.allocator.free(text);
        test_source.diagnostics = .init(testing.allocator);
        errdefer test_source.diagnostics.deinit();
        test_source.data = try gltf.parseBytes(text, &test_source.diagnostics.writer);
        errdefer cgltf.free(test_source.data);
        test_source.collector = try .init(testing.allocator, test_source.data, &test_source.diagnostics.writer);
        errdefer test_source.collector.deinit();
        test_source.source = try .init(testing.allocator, &test_source.collector, beside);
    }

    fn deinit(test_source: *TestSource) void {
        test_source.source.deinit();
        test_source.collector.deinit();
        cgltf.free(test_source.data);
        test_source.diagnostics.deinit();
    }

    fn describe(test_source: *TestSource) Error!MaterialList.Description {
        return test_source.source.describe(&test_source.data.materials.?[0]);
    }
};

const beside_text =
    \\<materialx version="1.39"><open_pbr_surface name="s" type="surfaceshader"><input name="base_metalness" type="float" value="0.5"/></open_pbr_surface>
    \\<surfacematerial name="Red_paint_001" type="material"><input name="surfaceshader" type="surfaceshader" nodename="s"/></surfacematerial></materialx>
;

const carried_material =
    \\{"name":"Red paint.001","doubleSided":true,"extensions":{"OUSIA_materials_materialx":{"version":1,"images":[{"file":"x.png","source":1}],
    \\"document":"<materialx version='1.39'><image name='i' type='float'><input name='file' type='filename' value='x.png'/></image><open_pbr_surface name='s' type='surfaceshader'><input name='base_metalness' type='float' nodename='i'/></open_pbr_surface><surfacematerial name='M' type='material'><input name='surfaceshader' type='surfaceshader' nodename='s'/></surfacematerial></materialx>"}}}
;

test "a document beside the glTF describes the material of its name" {
    var t: TestSource = undefined;
    try t.init("{\"name\":\"Red paint.001\",\"doubleSided\":true}", beside_text);
    defer t.deinit();
    const m = (try t.describe()).material;
    try testing.expectEqual(0.5, m.base_metalness.value);
    try testing.expectEqual(0.3, m.specular_roughness.value);
    try testing.expectEqual(1, m.double_sided);
    var list: MaterialList = .{};
    defer list.deinit(testing.allocator);
    try t.source.finish(&list);
    try testing.expectEqualStrings("", t.diagnostics.written());
}

test "MaterialX in the glTF finds its images there" {
    var t: TestSource = undefined;
    try t.init(carried_material, null);
    defer t.deinit();
    const m = (try t.describe()).material;
    const use = t.collector.uses.items[m.base_metalness.texture];
    try testing.expectEqualStrings("b.png", t.collector.images.items[use.image].source.file);
    var list: MaterialList = .{};
    defer list.deinit(testing.allocator);
    try t.source.finish(&list);
    try testing.expectEqual(1, list.textures.items.len);
}

test "a material described twice is refused" {
    var t: TestSource = undefined;
    try t.init(carried_material, beside_text);
    defer t.deinit();
    try testing.expectError(error.InvalidGltf, t.describe());
}

test "a material whose relief shadows itself asks for horizons of its normal map" {
    const normal = ",\"normalTexture\":{\"index\":0}";
    const cases = [_]struct { rest: []const u8, property: []const u8, wanted: bool, warns: bool = false }{
        .{ .rest = normal, .property = "\"relief_shadows\":true", .wanted = true },
        .{ .rest = normal, .property = "\"relief_shadows\":1.0", .wanted = true },
        .{ .rest = normal, .property = "\"relief_shadows\":false", .wanted = false },
        .{ .rest = normal, .property = "", .wanted = false },
        .{ .rest = "", .property = "\"relief_shadows\":true", .wanted = false, .warns = true },
        .{ .rest = normal ++ ",\"alphaMode\":\"BLEND\"", .property = "\"relief_shadows\":true", .wanted = false, .warns = true },
    };
    for (cases) |case| {
        const material = try std.mem.concat(testing.allocator, u8, &.{ "{\"name\":\"wall\",\"pbrMetallicRoughness\":{}", case.rest, ",\"extras\":{", case.property, "}}],\"textures\":[{\"source\":0}" });
        defer testing.allocator.free(material);
        var t: TestSource = undefined;
        try t.init(material, null);
        defer t.deinit();
        const m = (try t.describe()).material;
        const texture = if (case.wanted) m.geometry_normal.texture else core.material_format.none;
        try testing.expectEqual(texture, m.horizons_even.texture);
        try testing.expectEqual(texture, m.horizons_odd.texture);
        try testing.expectEqual(case.warns, std.mem.indexOf(u8, t.diagnostics.written(), "is ignored") != null);
    }
}

test "a relief shadows property that is not a checkbox is refused" {
    var t: TestSource = undefined;
    try t.init("{\"name\":\"wall\",\"pbrMetallicRoughness\":{},\"extras\":{\"relief_shadows\":\"yes\"}}", null);
    defer t.deinit();
    try testing.expectError(error.InvalidGltf, t.describe());
    try testing.expect(std.mem.indexOf(u8, t.diagnostics.written(), "'relief_shadows' must be a checkbox") != null);
}

test "a document that matches nothing is warned about" {
    var t: TestSource = undefined;
    try t.init("{\"name\":\"other\",\"pbrMetallicRoughness\":{}}", beside_text);
    defer t.deinit();
    _ = try t.describe();
    var list: MaterialList = .{};
    defer list.deinit(testing.allocator);
    try t.source.finish(&list);
    try testing.expect(std.mem.indexOf(u8, t.diagnostics.written(), "no material named") != null);
}

test "a damaged or newer extension is refused" {
    for ([_][]const u8{
        "{\"version\":2,\"document\":\"\"}",
        "{\"version\":1,\"document\":\"<materialx version='1.39'>\"}",
        "{\"version\":1,\"document\":\"<materialx version='1.39'/>\"}",
        "{\"version\":1}",
        "{\"version\":1,\"document\":7}",
    }) |extension| {
        const material = try std.mem.concat(testing.allocator, u8, &.{ "{\"name\":\"m\",\"extensions\":{\"OUSIA_materials_materialx\":", extension, "}}" });
        defer testing.allocator.free(material);
        var t: TestSource = undefined;
        try t.init(material, null);
        defer t.deinit();
        if (t.describe()) |_| return error.TestUnexpectedResult else |_| {}
        try testing.expect(t.diagnostics.written().len > 0);
    }
}

test "alpha blending stays blend, quietly" {
    var t: TestSource = undefined;
    try t.init("{\"name\":\"glass\",\"alphaMode\":\"BLEND\",\"pbrMetallicRoughness\":{}}", null);
    defer t.deinit();
    try testing.expectEqual(.blend, (try t.describe()).material.alpha_mode);
    try testing.expectEqual(0, t.diagnostics.written().len);
}
