//! The packed materials both `model_format` and `map_format` store: OpenPBR
//! v1.1's inputs under its names, units, and defaults. Anything that can
//! write these can be a source of materials.

const std = @import("std");
const packed_sections = @import("packed_sections.zig");

pub const Str = packed_sections.Str;

/// Marks an optional index (texture, section) as absent.
pub const none = packed_sections.none;

pub const AlphaMode = enum(u32) { @"opaque", mask, blend };

/// What a texture shows past its edges.
pub const Wrap = enum(u32) { repeat, clamp, mirror };

pub const Channel = enum(u32) { r, g, b, a };

/// A KTX2 image, with its path relative to the packed file's folder.
pub const Texture = extern struct {
    path: Str = .empty,
    wrap_u: Wrap = .repeat,
    wrap_v: Wrap = .repeat,
};

/// A number, multiplied by one channel of a texture if it has one. The
/// channel is linear, as alpha always is.
pub const Value = extern struct {
    value: f32,
    texture: u32 = none,
    channel: Channel = .r,

    pub fn of(value: f32) Value {
        return .{ .value = value };
    }

    /// Whether it can be anything but 0.
    pub fn used(value: Value) bool {
        return value.value != 0;
    }
};

/// A linear RGB colour, multiplied by an sRGB-encoded texture's if it has one.
pub const Color = extern struct {
    value: [3]f32,
    texture: u32 = none,

    pub fn gray(value: f32) Color {
        return .{ .value = @splat(value) };
    }
};

/// Tangent-space normals, +Y up the image; flat without a texture.
pub const Normal = extern struct {
    texture: u32 = none,
    /// Scales the normal's X and Y.
    scale: f32 = 1,
};

/// How high a material's own relief stands around each point, for its shadows:
/// the sine of the angle, over the mesh's surface, of the highest thing seen
/// in a direction, 0 to 1, linear. The directions are 45 deg apart from +U
/// toward up the image, every other one in an image of its own, in the red,
/// green, blue, and alpha. No shadows without both images.
pub const Horizons = extern struct {
    texture: u32 = none,
};

/// The direction anisotropy stretches highlights along: the mesh's tangent,
/// toward +U, turned by a texture and then by `rotation`.
pub const Tangent = extern struct {
    /// Turns the mesh's tangent to its red and green, the direction in
    /// tangent space (+U and +Y up the image) as `0.5 + 0.5 * x`, as glTF's
    /// anisotropy images hold it; `none` leaves it.
    texture: u32 = none,
    /// Radians, counter-clockwise as seen from outside.
    rotation: f32 = 0,
};

/// How a surface changes sound, at 400 Hz, 2.5 kHz, and 15 kHz. The defaults
/// are a generic solid. Fractions, 0 to 1.
pub const Acoustic = extern struct {
    /// Taken in by the surface as sound reflects off it.
    absorption: [3]f32 = .{ 0.1, 0.2, 0.3 },
    /// Of what reflects, how much goes off in random directions.
    scattering: f32 = 0.05,
    /// Passed through a wall `reference_thickness` thick. Halves each time
    /// the wall doubles, as the mass law has it, about 6 dB.
    transmission: [3]f32 = .{ 0.1, 0.05, 0.03 },
    /// Metres; above 0.
    reference_thickness: f32 = 0.1,
    /// 0 leaves the surface out of what sound can hit, such as an invisible wall.
    blocks_sound: u32 = 1,
};

/// How warm a surface is, for what lies on it, such as snow. The defaults are
/// a generic solid, as warm as the air.
pub const Heat = extern struct {
    /// Degrees Celsius above the air, such as an air vent's; below 0 for colder.
    warmth: f32 = 0,
    /// How slowly it follows the air as that warms or cools, times as slowly
    /// as a generic solid; above 0. Little for thin metal, much for thick stone.
    inertia: f32 = 1,
};

/// What a surface is made of, for every system that cares: each reads its own
/// part, and none owns it.
pub const Substance = extern struct {
    /// What its author called it, such as `wood`; empty when none was picked, which is generic.
    name: Str = .empty,
    sound: Acoustic = .{},
    heat: Heat = .{},
};

/// Light passing through the surface into what is behind it.
pub const Transmission = extern struct {
    weight: Value = .of(0),
    color: Color = .gray(1),
    /// How far in light takes on `color`, m; 0 colours it at the surface.
    depth: Value = .of(0),
    scatter: Color = .gray(0),
    scatter_anisotropy: Value = .of(0),
    dispersion_scale: Value = .of(0),
    dispersion_abbe_number: Value = .of(20),
    glass_detail: GlassDetail = .{},
};

/// How a glass gives up its costliest parts with distance, over what the
/// renderer asks of all glass (the renderer's `GlassDetail`).
pub const GlassDetail = extern struct {
    /// Multiplies every distance; 0 gives every part up at any distance.
    distance_multiplier: f32 = 1,
    dispersion: DetailStep = .{},
    trace: DetailStep = .{},
    layers: DetailStep = .{},
    refraction: DetailStep = .{},

    /// Its steps' field names, nearest first.
    pub const steps = [_][]const u8{ "dispersion", "trace", "layers", "refraction" };

    /// Whether its numbers are finite and not negative, and its drops known.
    fn isSound(detail: GlassDetail) bool {
        if (!(detail.distance_multiplier >= 0) or !std.math.isFinite(detail.distance_multiplier)) return false;
        inline for (steps) |name| {
            const step = @field(detail, name);
            if (!(step.distance >= 0 and step.fade_distance >= 0) or !std.math.isFinite(step.distance + step.fade_distance)) return false;
            switch (step.drop) {
                .renderers, .never, .at_once, .fading => {},
                _ => return false,
            }
        }
        return true;
    }
};

/// One part of `GlassDetail`.
pub const DetailStep = extern struct {
    drop: Drop = .renderers,
    /// Metres for a piece 1 m across, as the renderer's `GlassDetail` measures them.
    distance: f32 = 0,
    fade_distance: f32 = 0,
};

/// How a `DetailStep` gives its part up.
pub const Drop = enum(u32) {
    /// As the renderer's own step does; the step's distances are unused.
    renderers,
    never,
    at_once,
    fading,
    _,
};

/// Light scattering under the surface, as in skin or wax.
pub const Subsurface = extern struct {
    weight: Value = .of(0),
    color: Color = .gray(0.8),
    /// How far light travels, m, before `radius_scale`.
    radius: Value = .of(1),
    radius_scale: Color = .{ .value = .{ 1, 0.5, 0.25 } },
    scatter_anisotropy: Value = .of(0),
};

/// Fibres over everything else, as on cloth.
pub const Fuzz = extern struct {
    weight: Value = .of(0),
    color: Color = .gray(1),
    roughness: Value = .of(0.5),
};

/// A clear layer over the base, as of varnish.
pub const Coat = extern struct {
    weight: Value = .of(0),
    color: Color = .gray(1),
    roughness: Value = .of(0),
    roughness_anisotropy: Value = .of(0),
    ior: Value = .of(1.6),
    darkening: Value = .of(1),
    /// OpenPBR's `geometry_coat_normal`.
    normal: Normal = .{},
    /// OpenPBR's `geometry_coat_tangent`.
    tangent: Tangent = .{},
};

/// A layer thin enough to colour reflections, as of oil on water.
pub const ThinFilm = extern struct {
    weight: Value = .of(0),
    /// Micrometres.
    thickness: Value = .of(0.5),
    ior: Value = .of(1.4),
};

/// The parts every material has, and which of the others it has.
pub const Material = extern struct {
    name: Str = .empty,
    base_weight: Value = .of(1),
    base_color: Color = .gray(0.8),
    base_diffuse_roughness: Value = .of(0),
    base_metalness: Value = .of(0),
    specular_weight: Value = .of(1),
    specular_color: Color = .gray(1),
    specular_roughness: Value = .of(0.3),
    specular_ior: Value = .of(1.5),
    specular_roughness_anisotropy: Value = .of(0),
    /// Nits; a value of 1 shows `emission_color` as it is.
    emission_luminance: Value = .of(0),
    emission_color: Color = .gray(1),
    /// Of the base colour's texture, its alpha, when both have the same wrap modes.
    geometry_opacity: Value = .of(1),
    geometry_normal: Normal = .{},
    geometry_tangent: Tangent = .{},
    /// At 0, 90, 180, and 270 deg.
    horizons_even: Horizons = .{},
    /// At 45, 135, 225, and 315 deg.
    horizons_odd: Horizons = .{},
    /// 1 for a sheet with no inside, such as a leaf.
    geometry_thin_walled: u32 = 0,
    /// Indices into the sections of the same names, `none` when unused.
    transmission: u32 = none,
    subsurface: u32 = none,
    fuzz: u32 = none,
    coat: u32 = none,
    thin_film: u32 = none,
    alpha_mode: AlphaMode = .@"opaque",
    /// With `AlphaMode.mask`, opacity below this is not drawn.
    alpha_cutoff: f32 = 0.5,
    /// 1 draws back faces too.
    double_sided: u32 = 0,
    /// 1 asks a game to lay nothing over it, such as snow or moss.
    no_overlays: u32 = 0,
    substance: Substance = .{},
};

/// The parts of a material only some have: `Material`'s index field, and the
/// `Set` field it points into.
pub const optional_parts = [_]struct { index: []const u8, section: []const u8 }{
    .{ .index = "transmission", .section = "transmissions" },
    .{ .index = "subsurface", .section = "subsurfaces" },
    .{ .index = "fuzz", .section = "fuzzes" },
    .{ .index = "coat", .section = "coats" },
    .{ .index = "thin_film", .section = "thin_films" },
};

/// Every section of a packed file its materials are made of.
pub const Set = struct {
    strings: []const u8 = &.{},
    materials: []const Material = &.{},
    textures: []const Texture = &.{},
    transmissions: []const Transmission = &.{},
    subsurfaces: []const Subsurface = &.{},
    fuzzes: []const Fuzz = &.{},
    coats: []const Coat = &.{},
    thin_films: []const ThinFilm = &.{},

    /// The sections of a `Model` or `Map`, borrowed from it.
    pub fn of(file: anytype) Set {
        var set: Set = .{};
        inline for (@typeInfo(Set).@"struct".field_names) |name| @field(set, name) = @field(file, name);
        return set;
    }

    pub fn string(set: Set, str: Str) []const u8 {
        return set.strings[str.offset..][0..str.len];
    }

    /// Whether every index stays inside its section and every number is finite.
    pub fn valid(set: Set) bool {
        for (set.textures) |texture| if (!set.holds(texture)) return false;
        for (set.materials) |material| {
            if (!set.holds(material) or !set.holds(material.substance)) return false;
            if (!(material.substance.sound.reference_thickness > 0) or !(material.substance.heat.inertia > 0)) return false;
            inline for (optional_parts) |part| {
                if (!packed_sections.optionalInRange(@field(material, part.index), @field(set, part.section).len)) return false;
            }
        }
        inline for (optional_parts) |part| {
            for (@field(set, part.section)) |element| if (!set.holds(element)) return false;
        }
        return true;
    }

    /// Whether `element`'s strings, textures, and numbers are sound.
    fn holds(set: Set, element: anytype) bool {
        const info = @typeInfo(@TypeOf(element)).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            const field = @field(element, name);
            const sound = switch (Field) {
                Str => packed_sections.inRange(field.offset, field.len, set.strings.len),
                Value => std.math.isFinite(field.value) and packed_sections.optionalInRange(field.texture, set.textures.len),
                Color => std.math.isFinite(field.value[0] + field.value[1] + field.value[2]) and packed_sections.optionalInRange(field.texture, set.textures.len),
                Normal => std.math.isFinite(field.scale) and packed_sections.optionalInRange(field.texture, set.textures.len),
                Tangent => std.math.isFinite(field.rotation) and packed_sections.optionalInRange(field.texture, set.textures.len),
                Horizons => packed_sections.optionalInRange(field.texture, set.textures.len),
                f32 => std.math.isFinite(field),
                GlassDetail => field.isSound(),
                else => true,
            };
            if (!sound) return false;
        }
        return true;
    }
};

const testing = std.testing;

test "indices and numbers out of range are refused" {
    const good: Material = .{ .base_color = .{ .value = @splat(1), .texture = 0 }, .coat = 0 };
    const textures = [_]Texture{.{}};
    const coats = [_]Coat{.{ .weight = .of(1) }};
    try testing.expect((Set{ .materials = &.{good}, .textures = &textures, .coats = &coats }).valid());

    var bad = good;
    bad.base_color.texture = 1;
    try testing.expect(!(Set{ .materials = &.{bad}, .textures = &textures, .coats = &coats }).valid());
    bad = good;
    bad.fuzz = 0;
    try testing.expect(!(Set{ .materials = &.{bad}, .textures = &textures, .coats = &coats }).valid());
    bad = good;
    bad.substance.heat.inertia = 0;
    try testing.expect(!(Set{ .materials = &.{bad}, .textures = &textures, .coats = &coats }).valid());
    bad = good;
    bad.specular_ior.value = std.math.nan(f32);
    try testing.expect(!(Set{ .materials = &.{bad}, .textures = &textures, .coats = &coats }).valid());
    try testing.expect(!(Set{ .coats = &.{.{ .normal = .{ .texture = 3 } }} }).valid());
    try testing.expect(!(Set{ .materials = &.{.{ .geometry_tangent = .{ .texture = 0 } }} }).valid());
    try testing.expect(!(Set{ .materials = &.{.{ .horizons_odd = .{ .texture = 1 } }}, .textures = &textures }).valid());
    try testing.expect(!(Set{ .transmissions = &.{.{ .glass_detail = .{ .trace = .{ .drop = @fromBackingInt(@intCast(9)) } } }} }).valid());
    try testing.expect(!(Set{ .transmissions = &.{.{ .glass_detail = .{ .layers = .{ .distance = -1 } } }} }).valid());
    try testing.expect(!(Set{ .transmissions = &.{.{ .glass_detail = .{ .distance_multiplier = std.math.inf(f32) } }} }).valid());
    try testing.expect(!(Set{ .textures = &.{.{ .path = .{ .offset = 0, .len = 1 } }} }).valid());
}
