//! glTF's metallic-roughness material and its extensions, as the nearest
//! OpenPBR values. What has no match is listed in `doc/MODELS.md`.

const std = @import("std");
const core = @import("core");
const gltf = @import("gltf.zig");
const mipmaps = @import("mipmaps.zig");
const material_textures = @import("material_textures.zig");
const MaterialList = @import("MaterialList.zig");
const UvTransform = @import("UvTransform.zig");
const cgltf = gltf.cgltf;
const format = core.material_format;
const Description = MaterialList.Description;
const Error = gltf.Error;

/// glTF's clear coat has a fixed index of refraction.
const clearcoat_ior = 1.5;
/// The Abbe number `KHR_materials_dispersion`'s strength of 1 stands for.
const dispersion_abbe_number = 20;
const nanometres_per_micrometre = 1000;

/// `material` as OpenPBR, its images collected with `collector`. Its name is
/// left for the caller to store.
pub fn convert(collector: *material_textures.Collector, material: *const cgltf.Material) Error!Description {
    var converter: Converter = .{
        .collector = collector,
        .material = material,
        .name = std.mem.span(material.name orelse "(unnamed)"),
    };
    try converter.refuseEmpty();
    try converter.base();
    try converter.specular();
    try converter.emission();
    try converter.layers();
    try converter.volume();
    var description = converter.description;
    if (converter.uv) |uv| description.uv = uv;
    return description;
}

/// `material`'s own settings, which MaterialX has no say in.
pub fn sides(material: *const cgltf.Material) u32 {
    return @intFromBool(material.double_sided != 0);
}

const Converter = struct {
    collector: *material_textures.Collector,
    material: *const cgltf.Material,
    name: []const u8,
    description: Description = .{},
    /// What the images so far are placed by.
    uv: ?UvTransform = null,

    /// Blender writes nothing but a name for a node its exporter does not know.
    fn refuseEmpty(converter: *Converter) Error!void {
        const m = converter.material;
        const says_something = m.has_pbr_metallic_roughness != 0 or m.extensions_count != 0 or m.unlit != 0 or
            m.normal_texture.texture != null or m.emissive_texture.texture != null or
            std.mem.indexOfNone(f32, &m.emissive_factor, &.{0}) != null or hasKnownExtension(m);
        if (!says_something) {
            return gltf.fail(converter.collector.diagnostics, "material '{s}' is empty: Blender exports an OpenPBR BSDF (and a Principled BSDF left white, metallic, and fully rough) as nothing; use the Ousia add-on, a .mtlx file, or a Principled BSDF", .{converter.name});
        }
        if (m.has_pbr_specular_glossiness != 0 and m.has_pbr_metallic_roughness == 0) {
            return gltf.unsupported(converter.collector.diagnostics, "material '{s}': specular-glossiness is not supported; export metallic-roughness", .{converter.name});
        }
    }

    fn base(converter: *Converter) Error!void {
        const m = converter.material;
        const out = &converter.description.material;
        out.double_sided = sides(m);
        out.alpha_cutoff = m.alpha_cutoff;
        out.alpha_mode = switch (m.alpha_mode) {
            .@"opaque" => .@"opaque",
            .mask => .mask,
            .blend => .blend,
        };
        out.base_color = .gray(1);
        out.specular_roughness = .of(1);
        out.geometry_normal = try converter.normal(m.normal_texture);
        // Without the block, glTF's default is white metal, which is not what an unset material means to an artist.
        if (m.has_pbr_metallic_roughness == 0) return;
        const pbr = m.pbr_metallic_roughness;
        out.base_color = try converter.color(pbr.base_color_factor[0..3].*, pbr.base_color_texture);
        out.base_metalness = try converter.value(pbr.metallic_factor, pbr.metallic_roughness_texture, .b);
        out.specular_roughness = try converter.value(pbr.roughness_factor, pbr.metallic_roughness_texture, .g);
        if (out.alpha_mode == .@"opaque") return;
        out.geometry_opacity = .{
            .value = pbr.base_color_factor[3],
            // The same use as the colour's, so one texture can hold both.
            .texture = out.base_color.texture,
            .channel = .a,
        };
    }

    fn specular(converter: *Converter) Error!void {
        const m = converter.material;
        const out = &converter.description.material;
        if (m.has_ior != 0) out.specular_ior = .of(m.ior.ior);
        if (m.has_specular != 0) {
            out.specular_weight = try converter.value(m.specular.specular_factor, m.specular.specular_texture, .a);
            out.specular_color = try converter.color(m.specular.specular_color_factor, m.specular.specular_color_texture);
        }
        if (m.has_anisotropy != 0) try converter.anisotropy();
    }

    /// glTF stretches the highlight to `lerp(a, 1, strength^2)` along the
    /// tangent and keeps `a` across it; OpenPBR widens one as it narrows the other.
    fn anisotropy(converter: *Converter) Error!void {
        const from = converter.material.anisotropy;
        const out = &converter.description.material;
        out.geometry_tangent = .{ .texture = try converter.use(from.anisotropy_texture, .linear), .rotation = from.anisotropy_rotation };
        if (from.anisotropy_texture.texture != null or out.specular_roughness.texture != format.none) {
            out.specular_roughness_anisotropy = try converter.value(from.anisotropy_strength, from.anisotropy_texture, .b);
            return;
        }
        const roughness = out.specular_roughness.value;
        const across = roughness * roughness;
        const along = std.math.lerp(across, 1, from.anisotropy_strength * from.anisotropy_strength);
        if (along <= 0) return;
        out.specular_roughness_anisotropy = .of(1 - across / along);
        out.specular_roughness = .of(@sqrt(@sqrt((along * along + across * across) / 2)));
    }

    fn emission(converter: *Converter) Error!void {
        const m = converter.material;
        const out = &converter.description.material;
        if (m.unlit != 0) {
            out.emission_luminance = .of(1);
            out.emission_color = out.base_color;
            out.base_weight = .of(0);
            out.specular_weight = .of(0);
            return;
        }
        if (std.mem.indexOfNone(f32, &m.emissive_factor, &.{0}) == null) return;
        out.emission_luminance = .of(if (m.has_emissive_strength != 0) m.emissive_strength.emissive_strength else 1);
        out.emission_color = try converter.color(m.emissive_factor, m.emissive_texture);
    }

    fn layers(converter: *Converter) Error!void {
        const m = converter.material;
        const out = &converter.description;
        if (m.has_clearcoat != 0 and m.clearcoat.clearcoat_factor != 0) {
            out.coat = .{
                .weight = try converter.value(m.clearcoat.clearcoat_factor, m.clearcoat.clearcoat_texture, .r),
                .roughness = try converter.value(m.clearcoat.clearcoat_roughness_factor, m.clearcoat.clearcoat_roughness_texture, .g),
                .ior = .of(clearcoat_ior),
                .darkening = .of(0),
                .normal = try converter.normal(m.clearcoat.clearcoat_normal_texture),
            };
        }
        const sheen = m.sheen.sheen_color_factor;
        const sheen_max = @max(sheen[0], sheen[1], sheen[2]);
        if (m.has_sheen != 0 and sheen_max > 0) {
            out.fuzz = .{
                .weight = .of(sheen_max),
                .color = try converter.color(.{ sheen[0] / sheen_max, sheen[1] / sheen_max, sheen[2] / sheen_max }, m.sheen.sheen_color_texture),
                .roughness = try converter.value(m.sheen.sheen_roughness_factor, m.sheen.sheen_roughness_texture, .a),
            };
        }
        if (m.has_iridescence != 0 and m.iridescence.iridescence_factor != 0) {
            out.thin_film = .{
                .weight = try converter.value(m.iridescence.iridescence_factor, m.iridescence.iridescence_texture, .r),
                .thickness = try converter.filmThickness(),
                .ior = .of(m.iridescence.iridescence_ior),
            };
        }
    }

    fn filmThickness(converter: *Converter) Error!format.Value {
        const film = converter.material.iridescence;
        const thickest = film.iridescence_thickness_max / nanometres_per_micrometre;
        const ranges_from_zero = film.iridescence_thickness_min == 0;
        if (film.iridescence_thickness_texture.texture != null and !ranges_from_zero) {
            try converter.warn("its thin film's thickness image was dropped, as it does not range from 0");
            return .of(thickest);
        }
        return converter.value(thickest, film.iridescence_thickness_texture, .g);
    }

    fn volume(converter: *Converter) Error!void {
        const m = converter.material;
        const out = &converter.description;
        if (m.has_transmission != 0 and m.transmission.transmission_factor != 0) {
            out.transmission.weight = try converter.value(m.transmission.transmission_factor, m.transmission.transmission_texture, .r);
            out.transmission.color = out.material.base_color;
            const thick = m.has_volume != 0 and m.volume.thickness_factor > 0;
            out.material.geometry_thin_walled = @intFromBool(!thick);
            // Without the extension's distance, cgltf says the largest float.
            if (thick and m.volume.attentuation_distance < std.math.floatMax(f32)) {
                out.transmission.color = .{ .value = m.volume.attentuation_color };
                out.transmission.depth = .of(m.volume.attentuation_distance);
            }
            if (m.has_dispersion != 0) {
                out.transmission.dispersion_scale = .of(m.dispersion.dispersion);
                out.transmission.dispersion_abbe_number = .of(dispersion_abbe_number);
            }
        }
        const through = m.diffuse_transmission;
        if (m.has_diffuse_transmission != 0 and through.diffuse_transmission_factor != 0) {
            out.material.geometry_thin_walled = 1;
            out.subsurface = .{
                .weight = try converter.value(through.diffuse_transmission_factor, through.diffuse_transmission_texture, .a),
                .color = try converter.color(through.diffuse_transmission_color_factor, through.diffuse_transmission_color_texture),
                // In a thin wall, 1 sends all of the light through.
                .scatter_anisotropy = .of(1),
            };
        }
    }

    fn value(converter: *Converter, factor: f32, view: cgltf.TextureView, channel: format.Channel) Error!format.Value {
        const texture = if (factor == 0) format.none else try converter.use(view, .linear);
        return .{ .value = factor, .texture = texture, .channel = if (texture == format.none) .r else channel };
    }

    fn color(converter: *Converter, factor: [3]f32, view: cgltf.TextureView) Error!format.Color {
        return .{ .value = factor, .texture = try converter.use(view, .srgb) };
    }

    fn normal(converter: *Converter, view: cgltf.TextureView) Error!format.Normal {
        return .{ .texture = try converter.use(view, .linear), .scale = if (view.texture == null) 1 else view.scale };
    }

    /// The use of `view`'s image, `none` without one.
    fn use(converter: *Converter, view: cgltf.TextureView, color_space: mipmaps.ColorSpace) Error!u32 {
        const collector = converter.collector;
        const texture = view.texture orelse return format.none;
        const image = texture.image orelse return format.none;
        const moved = view.has_transform != 0;
        const uv_set = if (moved and view.transform.has_texcoord != 0) view.transform.texcoord else view.texcoord;
        if (uv_set != 0) {
            return gltf.unsupported(collector.diagnostics, "material '{s}': an image uses another UV map than the first", .{converter.name});
        }
        const uv: UvTransform = if (moved) .placed(view.transform.scale, view.transform.rotation, view.transform.offset) else .identity;
        if (!uv.equals(converter.uv orelse uv)) {
            return gltf.unsupported(collector.diagnostics, "material '{s}': its images are placed differently; they must share one scale, rotation, and offset", .{converter.name});
        }
        converter.uv = uv;
        const images = gltf.slice(cgltf.Image, collector.data.images, collector.data.images_count);
        const entry = try collector.gltfImage(gltf.indexOf(cgltf.Image, images, image));
        const sampler = texture.sampler orelse return collector.use(entry, color_space, .repeat, .repeat);
        return collector.use(entry, color_space, wrap(&sampler.wrap_s), wrap(&sampler.wrap_t));
    }

    fn warn(converter: *Converter, message: []const u8) Error!void {
        try converter.collector.diagnostics.print("material '{s}': {s}\n", .{ converter.name, message });
    }
};

fn hasKnownExtension(m: *const cgltf.Material) bool {
    inline for (@typeInfo(cgltf.Material).@"struct".field_names) |name| {
        if (comptime std.mem.startsWith(u8, name, "has_")) {
            if (@field(m, name) != 0) return true;
        }
    }
    return false;
}

/// Read as the number it is, since cgltf does not check the file's.
fn wrap(mode: *const cgltf.WrapMode) format.Wrap {
    const number: *const c_int = @ptrCast(mode);
    return switch (number.*) {
        @backingInt(cgltf.WrapMode.clamp_to_edge) => .clamp,
        @backingInt(cgltf.WrapMode.mirrored_repeat) => .mirror,
        else => .repeat,
    };
}

const testing = std.testing;

const Converted = struct {
    data: *cgltf.Data,
    diagnostics: std.Io.Writer.Allocating,
    collector: material_textures.Collector,

    /// The glTF whose only material is `material`, as JSON.
    fn init(converted: *Converted, material: []const u8) !void {
        const head =
            \\{"asset":{"version":"2.0"},
            \\"images":[{"uri":"base.png"},{"uri":"normal.png"},{"uri":"rough.png"},{"uri":"glow.png"}],
            \\"samplers":[{"wrapS":33071,"wrapT":33648}],
            \\"textures":[{"source":0},{"source":1},{"source":2},{"source":3},{"source":0,"sampler":0}],
            \\"materials":[
        ;
        const text = try std.mem.concat(testing.allocator, u8, &.{ head, material, "]}" });
        defer testing.allocator.free(text);
        converted.diagnostics = .init(testing.allocator);
        errdefer converted.diagnostics.deinit();
        converted.data = try gltf.parseBytes(text, &converted.diagnostics.writer);
        errdefer cgltf.free(converted.data);
        converted.collector = try .init(testing.allocator, converted.data, &converted.diagnostics.writer);
    }

    fn deinit(converted: *Converted) void {
        converted.collector.deinit();
        cgltf.free(converted.data);
        converted.diagnostics.deinit();
    }

    fn convertFirst(converted: *Converted) Error!Description {
        return convert(&converted.collector, &converted.data.materials.?[0]);
    }

    fn expectFile(converted: *Converted, file: []const u8, color_space: mipmaps.ColorSpace, texture: u32) !void {
        const found = converted.collector.uses.items[texture];
        try testing.expectEqualStrings(file, converted.collector.images.items[found.image].source.file);
        try testing.expectEqual(color_space, found.color_space);
    }
};

fn expectRefused(want: Error, material: []const u8, message: []const u8) !void {
    var converted: Converted = undefined;
    try converted.init(material);
    defer converted.deinit();
    try testing.expectError(want, converted.convertFirst());
    try testing.expect(std.mem.indexOf(u8, converted.diagnostics.written(), message) != null);
}

test "the core material converts, with data images kept linear" {
    var converted: Converted = undefined;
    try converted.init(
        \\{"name":"m","alphaMode":"MASK","alphaCutoff":0.25,"doubleSided":true,
        \\ "normalTexture":{"index":1,"scale":0.5},"emissiveTexture":{"index":3},"emissiveFactor":[1,0.5,0],
        \\ "extensions":{"KHR_materials_emissive_strength":{"emissiveStrength":2}},
        \\ "pbrMetallicRoughness":{"baseColorTexture":{"index":0},"metallicRoughnessTexture":{"index":2},
        \\  "baseColorFactor":[1,0,0,0.5],"metallicFactor":0.25,"roughnessFactor":0.75}}
    );
    defer converted.deinit();
    const description = try converted.convertFirst();
    const m = description.material;
    try testing.expectEqual([3]f32{ 1, 0, 0 }, m.base_color.value);
    try converted.expectFile("base.png", .srgb, m.base_color.texture);
    try testing.expectEqual(format.Value{ .value = 0.5, .texture = m.base_color.texture, .channel = .a }, m.geometry_opacity);
    try converted.expectFile("normal.png", .linear, m.geometry_normal.texture);
    try testing.expectEqual(0.5, m.geometry_normal.scale);
    try testing.expectEqual(0.25, m.base_metalness.value);
    try testing.expectEqual(.b, m.base_metalness.channel);
    try testing.expectEqual(0.75, m.specular_roughness.value);
    try testing.expectEqual(.g, m.specular_roughness.channel);
    try converted.expectFile("rough.png", .linear, m.specular_roughness.texture);
    try testing.expectEqual(2, m.emission_luminance.value);
    try testing.expectEqual([3]f32{ 1, 0.5, 0 }, m.emission_color.value);
    try converted.expectFile("glow.png", .srgb, m.emission_color.texture);
    try testing.expectEqual(.mask, m.alpha_mode);
    try testing.expectEqual(0.25, m.alpha_cutoff);
    try testing.expectEqual(1, m.double_sided);
    try testing.expectEqual(1.5, m.specular_ior.value);
}

test "every extension becomes its OpenPBR part" {
    var converted: Converted = undefined;
    try converted.init(
        \\{"name":"m","pbrMetallicRoughness":{"roughnessFactor":0.5},"extensions":{
        \\ "KHR_materials_ior":{"ior":1.4},
        \\ "KHR_materials_specular":{"specularFactor":0.5,"specularTexture":{"index":2},"specularColorFactor":[1,0.5,0],"specularColorTexture":{"index":2}},
        \\ "KHR_materials_clearcoat":{"clearcoatFactor":0.75,"clearcoatRoughnessFactor":0.1,"clearcoatRoughnessTexture":{"index":2},"clearcoatNormalTexture":{"index":1,"scale":2}},
        \\ "KHR_materials_sheen":{"sheenColorFactor":[0.5,0.25,0],"sheenRoughnessFactor":0.3},
        \\ "KHR_materials_iridescence":{"iridescenceFactor":1,"iridescenceIor":1.2,"iridescenceThicknessMinimum":0,"iridescenceThicknessMaximum":600,"iridescenceThicknessTexture":{"index":2}},
        \\ "KHR_materials_transmission":{"transmissionFactor":0.9},
        \\ "KHR_materials_volume":{"thicknessFactor":1,"attenuationColor":[0,1,0],"attenuationDistance":2},
        \\ "KHR_materials_dispersion":{"dispersion":0.5},
        \\ "KHR_materials_diffuse_transmission":{"diffuseTransmissionFactor":0.2,"diffuseTransmissionColorFactor":[1,0,0]}}}
    );
    defer converted.deinit();
    const d = try converted.convertFirst();
    try testing.expectEqual(1.4, d.material.specular_ior.value);
    try testing.expectEqual(0.5, d.material.specular_weight.value);
    try testing.expectEqual(.a, d.material.specular_weight.channel);
    try converted.expectFile("rough.png", .linear, d.material.specular_weight.texture);
    try converted.expectFile("rough.png", .srgb, d.material.specular_color.texture);
    try testing.expectEqual(0.75, d.coat.weight.value);
    try testing.expectEqual(.g, d.coat.roughness.channel);
    try testing.expectEqual(1.5, d.coat.ior.value);
    try testing.expectEqual(0, d.coat.darkening.value);
    try testing.expectEqual(2, d.coat.normal.scale);
    try testing.expectEqual(0.5, d.fuzz.weight.value);
    try testing.expectEqual([3]f32{ 1, 0.5, 0 }, d.fuzz.color.value);
    try testing.expectEqual(0.3, d.fuzz.roughness.value);
    try testing.expectEqual(1.2, d.thin_film.ior.value);
    try testing.expectApproxEqAbs(0.6, d.thin_film.thickness.value, 1e-6);
    try testing.expectEqual(0.9, d.transmission.weight.value);
    try testing.expectEqual([3]f32{ 0, 1, 0 }, d.transmission.color.value);
    try testing.expectEqual(2, d.transmission.depth.value);
    try testing.expectEqual(0.5, d.transmission.dispersion_scale.value);
    try testing.expectEqual(0.2, d.subsurface.weight.value);
    try testing.expectEqual(1, d.material.geometry_thin_walled);
}

test "glass with no thickness is a thin wall in its base colour" {
    var converted: Converted = undefined;
    try converted.init(
        \\{"pbrMetallicRoughness":{"baseColorFactor":[0,0.5,1,1]},"extensions":{"KHR_materials_transmission":{"transmissionFactor":1}}}
    );
    defer converted.deinit();
    const d = try converted.convertFirst();
    try testing.expectEqual([3]f32{ 0, 0.5, 1 }, d.transmission.color.value);
    try testing.expectEqual(1, d.material.geometry_thin_walled);
}

test "constant anisotropy keeps the highlight's two widths" {
    var converted: Converted = undefined;
    try converted.init(
        \\{"pbrMetallicRoughness":{"roughnessFactor":0.5},"extensions":{"KHR_materials_anisotropy":{"anisotropyStrength":0.6,"anisotropyRotation":0.7}}}
    );
    defer converted.deinit();
    const m = (try converted.convertFirst()).material;
    const squared = m.specular_roughness.value * m.specular_roughness.value;
    const across_share = 1 - m.specular_roughness_anisotropy.value;
    const along = squared * @sqrt(2 / (1 + across_share * across_share));
    try testing.expectApproxEqAbs(0.25 + 0.75 * 0.36, along, 1e-5);
    try testing.expectApproxEqAbs(0.25, along * across_share, 1e-5);
    try testing.expectEqual(format.Tangent{ .rotation = 0.7 }, m.geometry_tangent);
}

test "an anisotropy image gives the direction in red and green, and the strength in blue" {
    var converted: Converted = undefined;
    try converted.init(
        \\{"extensions":{"KHR_materials_anisotropy":{"anisotropyStrength":0.5,"anisotropyRotation":0.25,"anisotropyTexture":{"index":2}}}}
    );
    defer converted.deinit();
    const m = (try converted.convertFirst()).material;
    try converted.expectFile("rough.png", .linear, m.geometry_tangent.texture);
    try testing.expectEqual(0.25, m.geometry_tangent.rotation);
    try testing.expectEqual(format.Value{ .value = 0.5, .texture = m.geometry_tangent.texture, .channel = .b }, m.specular_roughness_anisotropy);
}

test "a material with neither the core block nor anything else is refused as empty" {
    try expectRefused(error.InvalidGltf, "{\"name\":\"paint\",\"doubleSided\":true}", "material 'paint' is empty");
}

test "a material that only glows is not metal" {
    var converted: Converted = undefined;
    try converted.init("{\"emissiveFactor\":[1,1,1]}");
    defer converted.deinit();
    const m = (try converted.convertFirst()).material;
    try testing.expectEqual(0, m.base_metalness.value);
    try testing.expectEqual(1, m.emission_luminance.value);
}

test "an image's wrap modes and placement are kept" {
    var converted: Converted = undefined;
    try converted.init(
        \\{"pbrMetallicRoughness":{"baseColorTexture":{"index":4,"extensions":{"KHR_texture_transform":{"offset":[0.5,0],"scale":[2,3]}}}}}
    );
    defer converted.deinit();
    const d = try converted.convertFirst();
    const use = converted.collector.uses.items[d.material.base_color.texture];
    try testing.expectEqual(.clamp, use.wrap_u);
    try testing.expectEqual(.mirror, use.wrap_v);
    try testing.expect(d.uv.equals(.placed(.{ 2, 3 }, 0, .{ 0.5, 0 })));
}

test "images placed differently, or on another UV map, are refused" {
    try expectRefused(error.Unsupported,
        \\{"name":"m","normalTexture":{"index":1},"pbrMetallicRoughness":{"baseColorTexture":{"index":0,"extensions":{"KHR_texture_transform":{"scale":[2,2]}}}}}
    , "placed differently");
    try expectRefused(error.Unsupported,
        \\{"name":"m","pbrMetallicRoughness":{"baseColorTexture":{"index":0,"texCoord":1}}}
    , "another UV map");
    try expectRefused(error.Unsupported,
        \\{"name":"m","pbrMetallicRoughness":{"baseColorTexture":{"index":0,"extensions":{"KHR_texture_transform":{"texCoord":1}}}}}
    , "another UV map");
}
