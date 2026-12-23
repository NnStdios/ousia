//! A `Material` as the scene shaders read it from push constants. Packed,
//! so it fits beside the passes' own constants in the 128 bytes every GPU
//! allows; reading it from a buffer made pixels up to half again as slow.

const std = @import("std");
const vk = @import("vulkan");
const Textures = @import("Textures.zig");
const Material = @import("../Material.zig");
const Texture = @import("../Texture.zig");

/// Must match `Material` in `shaders/scene.slang`. Plain data.
pub const MaterialConstants = extern struct {
    /// Colour times weight, and opacity.
    base_color: [4]f16,
    /// Colour times luminance, and the normal map's scale.
    emission: [4]f16,
    /// And weight.
    specular_color: [4]f16,
    /// Metalness, diffuse roughness, specular roughness, and IOR.
    surface: [4]f16,
    /// Anisotropy, the alpha cutoff, and the tangent's cosine and sine.
    detail: [4]f16,
    bits: Bits,
    /// Indexed by `Images`' fields.
    images: [@typeInfo(Images).@"enum".field_names.len]ImageSlot,

    /// `material` with each texture's slot. A destroyed one reads as absent
    /// and sets `stale`, for the caller to log once.
    pub fn init(material: *const Material, textures: *const Textures, stale: *bool) MaterialConstants {
        const weight = material.base_weight.value;
        const base = material.base_color.value;
        const luminance = material.emission_luminance.value;
        const glow = material.emission_color.value;
        const tint = material.specular_color.value;
        var slots: Slots = .{ .textures = textures, .stale = stale };
        slots.set(.base_color, material.base_color.image);
        slots.set(.normal, material.geometry_normal.image);
        slots.set(.metalness, material.base_metalness.image);
        slots.set(.roughness, material.specular_roughness.image);
        slots.set(.emission_color, material.emission_color.image);
        slots.set(.opacity, material.geometry_opacity.image);
        slots.set(.base_weight, material.base_weight.image);
        slots.set(.diffuse_roughness, material.base_diffuse_roughness.image);
        slots.set(.specular_weight, material.specular_weight.image);
        slots.set(.specular_color, material.specular_color.image);
        slots.set(.ior, material.specular_ior.image);
        slots.set(.anisotropy, material.specular_roughness_anisotropy.image);
        slots.set(.emission_luminance, material.emission_luminance.image);
        slots.set(.tangent, material.geometry_tangent.image);
        return .{
            .base_color = halves(.{ base[0] * weight, base[1] * weight, base[2] * weight, material.geometry_opacity.value }),
            .emission = halves(.{ glow[0] * luminance, glow[1] * luminance, glow[2] * luminance, material.geometry_normal.scale }),
            .specular_color = halves(.{ tint[0], tint[1], tint[2], material.specular_weight.value }),
            .surface = halves(.{ material.base_metalness.value, material.base_diffuse_roughness.value, material.specular_roughness.value, material.specular_ior.value }),
            .detail = halves(.{
                material.specular_roughness_anisotropy.value,
                material.alpha_cutoff,
                @cos(material.geometry_tangent.rotation),
                @sin(material.geometry_tangent.rotation),
            }),
            .bits = .{
                .grid = material.grid,
                .uncommon_images = slots.any(Images.first_uncommon),
                .metalness_channel = channelBits(material.base_metalness),
                .roughness_channel = channelBits(material.specular_roughness),
                .opacity_channel = channelBits(material.geometry_opacity),
                .base_weight_channel = channelBits(material.base_weight),
                .diffuse_roughness_channel = channelBits(material.base_diffuse_roughness),
                .specular_weight_channel = channelBits(material.specular_weight),
                .ior_channel = channelBits(material.specular_ior),
                .anisotropy_channel = channelBits(material.specular_roughness_anisotropy),
                .emission_luminance_channel = channelBits(material.emission_luminance),
                .layers = material.hasLayers(),
                .subsurface = material.scattersInside(),
            },
            .images = slots.images,
        };
    }

    /// Whether `material` uses what the plain shaders leave out; see `shaders/openpbr.slang`.
    pub fn isDetailed(material: *const Material) bool {
        return material.specular_roughness_anisotropy.value > 0 or
            material.base_diffuse_roughness.value > 0 or
            !std.meta.eql(material.specular_color, Material.Color.gray(1)) or
            material.base_weight.image != null or
            material.specular_weight.image != null or
            material.specular_ior.image != null or
            material.emission_luminance.image != null or
            material.hasLayers();
    }

    /// Which faces `material` culls, for `cmdSetCullMode`.
    pub fn cullMode(material: *const Material) vk.CullModeFlags {
        return if (material.double_sided) .{} else .{ .back = true };
    }
};

/// What a material has, so a shader skips the rest, and the channels its
/// numbers are read from. Must match the constants in `shaders/scene.slang`.
const Bits = packed struct(u32) {
    grid: bool,
    /// Any image from `Images.first_uncommon` on.
    uncommon_images: bool,
    metalness_channel: u2,
    roughness_channel: u2,
    opacity_channel: u2,
    base_weight_channel: u2,
    diffuse_roughness_channel: u2,
    specular_weight_channel: u2,
    ior_channel: u2,
    anisotropy_channel: u2,
    emission_luminance_channel: u2,
    /// A coat, fuzz, or thin film, read from `MaterialSections.layers`.
    layers: bool,
    /// Read from `MaterialSections.subsurface`.
    subsurface: bool,
    padding: u10 = 0,
};

/// Must match the order in `shaders/scene.slang`.
const Images = enum {
    base_color,
    normal,
    metalness,
    roughness,
    emission_color,
    opacity,
    base_weight,
    diffuse_roughness,
    specular_weight,
    specular_color,
    ior,
    anisotropy,
    emission_luminance,
    tangent,

    const first_uncommon: Images = .base_weight;
};

/// An image in the bindless set, and which of its `material_samplers` reads it.
pub const ImageSlot = packed struct(u16) {
    slot: u12 = 0,
    sampler: u4 = 0,

    /// Slot 0 is the white texture, which no image is.
    const none: ImageSlot = .{};

    /// A destroyed texture reads as none and sets `stale`.
    pub fn of(image: ?Material.Image, textures: *const Textures, stale: *bool) ImageSlot {
        const present = image orelse return .none;
        const slot = textures.descriptorIndex(present.texture) orelse {
            stale.* = true;
            return .none;
        };
        return .{
            .slot = @intCast(slot),
            .sampler = @intCast(Textures.materialSampler(present.wrap_u, present.wrap_v)),
        };
    }
};

const Slots = struct {
    textures: *const Textures,
    stale: *bool,
    images: [@typeInfo(Images).@"enum".field_names.len]ImageSlot = @splat(.none),

    fn set(slots: *Slots, which: Images, image: ?Material.Image) void {
        slots.images[@backingInt(which)] = .of(image, slots.textures, slots.stale);
    }

    /// Whether any image from `first` on is there.
    fn any(slots: *const Slots, first: Images) bool {
        for (slots.images[@backingInt(first)..]) |image| if (image != ImageSlot.none) return true;
        return false;
    }
};

fn channelBits(value: Material.Value) u2 {
    return @intCast(@backingInt(value.channel));
}

fn halves(values: [4]f32) [4]f16 {
    var result: [4]f16 = undefined;
    for (&result, values) |*half, value| half.* = @floatCast(value);
    return result;
}

comptime {
    std.debug.assert(@sizeOf(MaterialConstants) == 72);
    std.debug.assert(Texture.index_bits == 12);
    std.debug.assert(Textures.material_sampler_count <= 1 << 4);
}

test "only what the plain shaders leave out makes a material detailed" {
    const image: Material.Image = .{ .texture = undefined };
    try std.testing.expect(!MaterialConstants.isDetailed(&.{}));
    try std.testing.expect(!MaterialConstants.isDetailed(&.{ .specular_weight = .of(0.5), .specular_ior = .of(2), .base_color = .{ .value = @splat(1), .image = image } }));
    try std.testing.expect(MaterialConstants.isDetailed(&.{ .specular_roughness_anisotropy = .of(0.5) }));
    try std.testing.expect(MaterialConstants.isDetailed(&.{ .specular_color = .gray(0.5) }));
    try std.testing.expect(MaterialConstants.isDetailed(&.{ .specular_weight = .{ .value = 1, .image = image } }));
    try std.testing.expect(MaterialConstants.isDetailed(&.{ .fuzz = .{} }));
    try std.testing.expect(!MaterialConstants.isDetailed(&.{ .coat = .{ .weight = .of(0) } }));
}
