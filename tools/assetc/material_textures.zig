//! The images a model's or map's materials use: where each one's converted
//! KTX2 goes, how to convert it, and where its source bytes are, embedded in
//! the glTF (as Blender's GLB export stores them) or in a file beside it.

const std = @import("std");
const gltf = @import("gltf.zig");
const cgltf = gltf.cgltf;
const core = @import("core");
const mipmaps = @import("mipmaps.zig");
const Error = gltf.Error;
const Material = core.material_format.Material;
const Str = core.material_format.Str;

/// One image to convert.
pub const Texture = struct {
    /// Where its KTX2 goes, relative to the packed file's folder; the path
    /// the materials hold.
    path: []const u8,
    source: Source,
    color_space: mipmaps.ColorSpace,
};

pub const Source = union(enum) {
    /// The encoded image (PNG or JPEG).
    embedded: []const u8,
    /// The image file, relative to the glTF's folder.
    file: []const u8,
};

/// Frees `textures` and everything in them, as `Collector.finish` allocated them.
pub fn free(allocator: std.mem.Allocator, textures: []const Texture) void {
    freeEach(allocator, textures);
    allocator.free(textures);
}

fn freeEach(allocator: std.mem.Allocator, textures: []const Texture) void {
    for (textures) |texture| {
        allocator.free(texture.path);
        switch (texture.source) {
            inline else => |bytes| allocator.free(bytes),
        }
    }
}

/// Gathers each used image once; free with `deinit`.
pub const Collector = struct {
    allocator: std.mem.Allocator,
    data: *const cgltf.Data,
    /// Prefixed to every texture path: the model's or map's name.
    folder: []const u8,
    diagnostics: *std.Io.Writer,
    textures: std.ArrayList(Texture) = .empty,
    /// Per glTF image, its entry in `textures` once collected.
    collected: []?u32,

    pub fn init(allocator: std.mem.Allocator, data: *const cgltf.Data, folder: []const u8, diagnostics: *std.Io.Writer) error{OutOfMemory}!Collector {
        const collected = try allocator.alloc(?u32, data.images_count);
        @memset(collected, null);
        return .{ .allocator = allocator, .data = data, .folder = folder, .diagnostics = diagnostics, .collected = collected };
    }

    pub fn deinit(collector: *Collector) void {
        freeEach(collector.allocator, collector.textures.items);
        collector.textures.deinit(collector.allocator);
        collector.allocator.free(collector.collected);
    }

    /// The KTX2 path for `view`'s image, collecting the image the first
    /// time; null when `view` has none. An image cannot be colour for one
    /// material and data for another. Valid until `deinit` or `finish`.
    pub fn pathOf(collector: *Collector, view: cgltf.TextureView, color_space: mipmaps.ColorSpace) Error!?[]const u8 {
        const image = (view.texture orelse return null).image orelse return null;
        const images = gltf.slice(cgltf.Image, collector.data.images, collector.data.images_count);
        const index = gltf.indexOf(cgltf.Image, images, image);
        if (collector.collected[index]) |entry| {
            const texture = collector.textures.items[entry];
            if (texture.color_space != color_space) {
                return gltf.fail(collector.diagnostics, "image '{s}' is used both as colour and as data; give each use its own image", .{texture.path});
            }
            return texture.path;
        }

        const allocator = collector.allocator;
        const source = try collector.readSource(image, index);
        errdefer switch (source) {
            inline else => |bytes| allocator.free(bytes),
        };
        const stem = switch (source) {
            .file => |file| std.fs.path.stem(file),
            .embedded => if (image.name) |name| std.mem.span(name) else "",
        };
        const path = try texturePath(allocator, collector.folder, stem, index);
        errdefer allocator.free(path);
        for (collector.textures.items) |other| if (std.mem.eql(u8, other.path, path)) {
            return gltf.fail(collector.diagnostics, "two images both become '{s}'; rename one", .{path});
        };
        collector.collected[index] = @intCast(collector.textures.items.len);
        try collector.textures.append(allocator, .{ .path = path, .source = source, .color_space = color_space });
        return path;
    }

    /// Hands over every texture collected so far (free with `free`); paths
    /// returned before are no longer valid.
    pub fn finish(collector: *Collector) error{OutOfMemory}![]Texture {
        @memset(collector.collected, null);
        return collector.textures.toOwnedSlice(collector.allocator);
    }

    /// `material` packed, its images collected and their paths stored with
    /// `addString(strings, path)`, which also stores its name. Alpha blending
    /// has no pass yet, so those materials are warned about and draw opaque.
    pub fn pack(collector: *Collector, material: *const cgltf.Material, strings: anytype, comptime addString: fn (@TypeOf(strings), []const u8) Error!Str) Error!Material {
        const name = std.mem.span(material.name orelse "");
        if (material.alpha_mode == .blend) {
            try collector.diagnostics.print("material '{s}': alpha blending is not supported yet; it draws opaque\n", .{name});
        }
        const emissive_strength = if (material.has_emissive_strength != 0) material.emissive_strength.emissive_strength else 1;
        var result: Material = .{
            .name = try addString(strings, name),
            .normal_scale = material.normal_texture.scale,
            .emissive = .{
                material.emissive_factor[0] * emissive_strength,
                material.emissive_factor[1] * emissive_strength,
                material.emissive_factor[2] * emissive_strength,
            },
            .alpha_mode = switch (material.alpha_mode) {
                .@"opaque" => .@"opaque",
                .mask => .mask,
                .blend => .blend,
            },
            .alpha_cutoff = material.alpha_cutoff,
            .double_sided = @intFromBool(material.double_sided != 0),
        };
        result.normal_texture = try collector.store(material.normal_texture, .linear, strings, addString);
        result.emissive_texture = try collector.store(material.emissive_texture, .srgb, strings, addString);
        if (material.has_pbr_metallic_roughness != 0) {
            const pbr = material.pbr_metallic_roughness;
            result.base_color = pbr.base_color_factor;
            result.metallic = pbr.metallic_factor;
            result.roughness = pbr.roughness_factor;
            result.base_color_texture = try collector.store(pbr.base_color_texture, .srgb, strings, addString);
            result.metallic_roughness_texture = try collector.store(pbr.metallic_roughness_texture, .linear, strings, addString);
        } else {
            // glTF's default is white metal, which is not what an unset material means to an artist.
            result.metallic = 0;
        }
        return result;
    }

    fn store(collector: *Collector, view: cgltf.TextureView, color_space: mipmaps.ColorSpace, strings: anytype, comptime addString: fn (@TypeOf(strings), []const u8) Error!Str) Error!Str {
        const path = try collector.pathOf(view, color_space) orelse return .empty;
        return addString(strings, path);
    }

    fn readSource(collector: *Collector, image: *const cgltf.Image, index: usize) Error!Source {
        const allocator = collector.allocator;
        if (image.buffer_view) |view| {
            const bytes = (view.getData() orelse return gltf.fail(collector.diagnostics, "image {d}: its data is missing", .{index}))[0..view.size];
            return .{ .embedded = try allocator.dupe(u8, bytes) };
        }
        const uri = std.mem.span(image.uri orelse return gltf.fail(collector.diagnostics, "image {d}: it has neither data nor a file", .{index}));
        if (std.mem.startsWith(u8, uri, "data:")) {
            return gltf.unsupported(collector.diagnostics, "image {d}: data: URIs are not supported; export as GLB or with separate files", .{index});
        }
        return .{ .file = try percentDecode(allocator, uri) };
    }
};

/// `folder/stem.ktx2`, with anything but ASCII letters, digits, `-`, `_`,
/// and `.` in `stem` made `_` so the path works on every file system; a
/// nameless image is called `image<index>`.
fn texturePath(allocator: std.mem.Allocator, folder: []const u8, stem: []const u8, index: usize) error{OutOfMemory}![]u8 {
    const path = if (stem.len == 0)
        try std.fmt.allocPrint(allocator, "{s}/image{d}.ktx2", .{ folder, index })
    else
        try std.fmt.allocPrint(allocator, "{s}/{s}.ktx2", .{ folder, stem });
    for (path[folder.len + 1 ..][0..stem.len]) |*c| {
        if (!std.ascii.isAlphanumeric(c.*) and c.* != '-' and c.* != '_' and c.* != '.') c.* = '_';
    }
    return path;
}

/// `uri` with each `%XX` escape decoded; malformed escapes stay as they are.
/// (zmesh does not expose `cgltf_decode_uri`; see UPSTREAM.md.)
fn percentDecode(allocator: std.mem.Allocator, uri: []const u8) error{OutOfMemory}![]u8 {
    const decoded = try allocator.alloc(u8, uri.len);
    var length: usize = 0;
    var i: usize = 0;
    while (i < uri.len) : (length += 1) {
        if (escapedByte(uri, i)) |byte| {
            decoded[length] = byte;
            i += 3;
        } else {
            decoded[length] = uri[i];
            i += 1;
        }
    }
    return allocator.realloc(decoded, length);
}

/// The byte `%XX` at `uri[i..]` stands for, or null when there is no such escape.
fn escapedByte(uri: []const u8, i: usize) ?u8 {
    if (uri[i] != '%' or i + 2 >= uri.len) return null;
    const high = std.fmt.charToDigit(uri[i + 1], 16) catch return null;
    const low = std.fmt.charToDigit(uri[i + 2], 16) catch return null;
    return high * 16 + low;
}

const testing = std.testing;

const test_gltf_head =
    \\{"asset":{"version":"2.0"},
    \\"images":[{"uri":"base.png"},{"uri":"normal.png"},{"uri":"rough.png"},{"uri":"glow.png"}],
    \\"textures":[{"source":0},{"source":1},{"source":2},{"source":3}],
    \\"materials":[
;

/// Packs the first material of the glTF with `materials`, given as JSON.
const TestPack = struct {
    data: *cgltf.Data,
    diagnostics: std.Io.Writer.Allocating,
    collector: Collector,
    strings: std.ArrayList(u8) = .empty,

    fn init(pack: *TestPack, materials: []const u8) !void {
        const text = try std.mem.concat(testing.allocator, u8, &.{ test_gltf_head, materials, "]}" });
        defer testing.allocator.free(text);
        pack.diagnostics = .init(testing.allocator);
        errdefer pack.diagnostics.deinit();
        pack.data = try gltf.parseBytes(text, &pack.diagnostics.writer);
        errdefer cgltf.free(pack.data);
        pack.collector = try .init(testing.allocator, pack.data, "m", &pack.diagnostics.writer);
        pack.strings = .empty;
    }

    fn deinit(pack: *TestPack) void {
        pack.collector.deinit();
        cgltf.free(pack.data);
        pack.diagnostics.deinit();
        pack.strings.deinit(testing.allocator);
    }

    fn add(pack: *TestPack, text: []const u8) Error!Str {
        const offset: u32 = @intCast(pack.strings.items.len);
        try pack.strings.appendSlice(testing.allocator, text);
        return .{ .offset = offset, .len = @intCast(text.len) };
    }

    fn material(pack: *TestPack, index: usize) Error!Material {
        return pack.collector.pack(&pack.data.materials.?[index], pack, add);
    }

    fn string(pack: *const TestPack, str: Str) []const u8 {
        return pack.strings.items[str.offset..][0..str.len];
    }
};

test "a material packs every input, with data images kept linear" {
    var pack: TestPack = undefined;
    try pack.init(
        \\{"name":"m","alphaMode":"MASK","alphaCutoff":0.25,"doubleSided":true,
        \\ "normalTexture":{"index":1,"scale":0.5},"emissiveTexture":{"index":3},"emissiveFactor":[1,0.5,0],
        \\ "extensions":{"KHR_materials_emissive_strength":{"emissiveStrength":2}},
        \\ "pbrMetallicRoughness":{"baseColorTexture":{"index":0},"metallicRoughnessTexture":{"index":2},
        \\  "baseColorFactor":[1,0,0,0.5],"metallicFactor":0.25,"roughnessFactor":0.75}}
    );
    defer pack.deinit();
    const material = try pack.material(0);
    try testing.expectEqualStrings("m", pack.string(material.name));
    try testing.expectEqualStrings("m/base.ktx2", pack.string(material.base_color_texture));
    try testing.expectEqualStrings("m/normal.ktx2", pack.string(material.normal_texture));
    try testing.expectEqualStrings("m/rough.ktx2", pack.string(material.metallic_roughness_texture));
    try testing.expectEqualStrings("m/glow.ktx2", pack.string(material.emissive_texture));
    try testing.expectEqual([4]f32{ 1, 0, 0, 0.5 }, material.base_color);
    try testing.expectEqual(0.5, material.normal_scale);
    try testing.expectEqual(0.25, material.metallic);
    try testing.expectEqual(0.75, material.roughness);
    try testing.expectEqual([3]f32{ 2, 1, 0 }, material.emissive);
    try testing.expectEqual(.mask, material.alpha_mode);
    try testing.expectEqual(0.25, material.alpha_cutoff);
    try testing.expectEqual(1, material.double_sided);

    const textures = pack.collector.textures.items;
    try testing.expectEqual(4, textures.len);
    for (textures) |texture| {
        const data = std.mem.endsWith(u8, texture.path, "normal.ktx2") or std.mem.endsWith(u8, texture.path, "rough.ktx2");
        try testing.expectEqual(if (data) mipmaps.ColorSpace.linear else .srgb, texture.color_space);
    }
}

test "a material with no metallic-roughness block is not metal" {
    var pack: TestPack = undefined;
    try pack.init("{\"name\":\"plain\"}");
    defer pack.deinit();
    const material = try pack.material(0);
    try testing.expectEqual(0, material.metallic);
}

test "alpha blending warns and stays blend" {
    var pack: TestPack = undefined;
    try pack.init("{\"name\":\"glass\",\"alphaMode\":\"BLEND\"}");
    defer pack.deinit();
    try testing.expectEqual(.blend, (try pack.material(0)).alpha_mode);
    try testing.expect(std.mem.indexOf(u8, pack.diagnostics.written(), "material 'glass'") != null);
}

test "one image as both colour and data is refused" {
    var pack: TestPack = undefined;
    try pack.init("{\"normalTexture\":{\"index\":0},\"pbrMetallicRoughness\":{\"baseColorTexture\":{\"index\":0}}}");
    defer pack.deinit();
    try testing.expectError(error.InvalidGltf, pack.material(0));
}

test "percent escapes in image URIs are decoded, malformed ones kept" {
    for ([_][2][]const u8{
        .{ "tex/My%20Wall.png", "tex/My Wall.png" },
        .{ "a%2", "a%2" },
        .{ "%zz%41%+1", "%zzA%+1" },
        .{ "plain.png", "plain.png" },
        .{ "", "" },
    }) |case| {
        const decoded = try percentDecode(testing.allocator, case[0]);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(case[1], decoded);
    }
}

test "texture paths keep only portable characters in the image's name" {
    const path = try texturePath(testing.allocator, "de_dust", "Brick wall (2)", 0);
    defer testing.allocator.free(path);
    try testing.expectEqualStrings("de_dust/Brick_wall__2_.ktx2", path);
    const nameless = try texturePath(testing.allocator, "de_dust", "", 7);
    defer testing.allocator.free(nameless);
    try testing.expectEqualStrings("de_dust/image7.ktx2", nameless);
}
