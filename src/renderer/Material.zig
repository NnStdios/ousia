//! How a 3D surface looks: OpenPBR's inputs under its names, units, and
//! defaults, those the renderer draws so far.

const core = @import("core");
const GlassDetail = @import("GlassDetail.zig");
const SurfaceShader = @import("SurfaceShader.zig");
const std = @import("std");
const Texture = @import("Texture.zig");

/// Plain data; copy it freely, as long as what `shader` points at lives. Textures are read by the mesh's UVs.
pub const Material = @This();

pub const Channel = core.material_format.Channel;
pub const Wrap = core.material_format.Wrap;

/// A texture and what it shows past its edges.
pub const Image = struct {
    texture: Texture,
    wrap_u: Wrap = .repeat,
    wrap_v: Wrap = .repeat,
};

/// A number, multiplied by one channel of an image if it has one.
pub const Value = struct {
    value: f32,
    image: ?Image = null,
    channel: Channel = .r,

    pub fn of(value: f32) Value {
        return .{ .value = value };
    }
};

/// A linear RGB colour, multiplied by an image's if it has one.
pub const Color = struct {
    value: [3]f32,
    image: ?Image = null,

    pub fn gray(value: f32) Color {
        return .{ .value = @splat(value) };
    }
};

/// Tangent-space normals, +Y up the image; flat without one. Read through
/// the mesh's tangents.
pub const Normal = struct {
    image: ?Image = null,
    /// Scales the normal's X and Y.
    scale: f32 = 1,
};

/// The direction anisotropy stretches highlights along: the mesh's tangent,
/// toward +U, turned by an image and then by `rotation`.
pub const Tangent = struct {
    /// The direction in tangent space in its red and green (+U and +Y up the
    /// image), as `0.5 + 0.5 * x`, as glTF's anisotropy images hold it.
    image: ?Image = null,
    /// Radians, counter-clockwise as seen from outside.
    rotation: f32 = 0,
};

/// Light passing through the surface into what is behind it, bent and
/// tinted, as through glass or water.
pub const Transmission = struct {
    /// How much of the base lets light through instead of scattering it
    /// diffusely; 0 to 1.
    weight: Value = .of(1),
    /// What light has become after `depth` inside; at the surface when `depth` is 0.
    color: Color = .gray(1),
    /// Metres.
    depth: Value = .of(0),
    /// What light scattered inside becomes, as in murky water or ice.
    scatter: Color = .gray(0),
    /// -1 (back toward the light) to 1 (on along its way).
    scatter_anisotropy: Value = .of(0),
    /// How much each colour bends by its own amount, splitting white into a rainbow.
    dispersion_scale: Value = .of(0),
    /// Lower splits colours further; 20 to 90 for real glass.
    dispersion_abbe_number: Value = .of(20),
};

/// A clear layer over everything else but fuzz, as of varnish.
pub const Coat = struct {
    weight: Value = .of(1),
    /// What light crossing it straight in and out again keeps.
    color: Color = .gray(1),
    roughness: Value = .of(0),
    roughness_anisotropy: Value = .of(0),
    ior: Value = .of(1.6),
    /// 0 to 1: how much light caught inside it darkens what is under it.
    darkening: Value = .of(1),
    normal: Normal = .{},
    /// Read only where `roughness_anisotropy` is above 0.
    tangent: Tangent = .{},
};

/// Fibres over everything else, as on cloth.
pub const Fuzz = struct {
    weight: Value = .of(1),
    color: Color = .gray(1),
    roughness: Value = .of(0.5),
};

/// A film thin enough to colour reflections, as of oil on water.
pub const ThinFilm = struct {
    weight: Value = .of(1),
    /// Micrometres.
    thickness: Value = .of(0.5),
    ior: Value = .of(1.4),
};

base_weight: Value = .of(1),
/// Multiplied by the vertex colours.
base_color: Color = .gray(0.8),
/// Above 0 spreads diffuse light as dust and clay do.
base_diffuse_roughness: Value = .of(0),
base_metalness: Value = .of(0),
specular_weight: Value = .of(1),
/// Tints a non-metal's reflections, and a metal's near its edges.
specular_color: Color = .gray(1),
specular_roughness: Value = .of(0.3),
specular_ior: Value = .of(1.5),
/// Above 0 stretches highlights along the tangent.
specular_roughness_anisotropy: Value = .of(0),
/// Nits; a value of 1 shows `emission_color` as it is.
emission_luminance: Value = .of(0),
emission_color: Color = .gray(1),
/// Compared with `alpha_cutoff`, or how much of what is behind it the surface covers with `blend`.
geometry_opacity: Value = .of(1),
geometry_normal: Normal = .{},
geometry_tangent: Tangent = .{},
/// Pixels with opacity below this are not drawn; 0 draws them all.
alpha_cutoff: f32 = 0,
/// Drawn over what is behind it by `geometry_opacity`, after everything
/// solid and far to near, writing no depth.
blend: bool = false,
/// Null lets no light through; see `Transmission`. Drawn with the
/// transparent things, as `blend` is.
transmission: ?Transmission = null,
/// How this glass gives up its costliest parts with distance, over what
/// `Renderer.setGlassDetail` asks of all glass.
glass_detail: GlassDetail.Override = .{},
/// Null for none, as for `fuzz` and `thin_film`; drawn by the detailed
/// shaders, so they cost nothing to materials without them.
coat: ?Coat = null,
fuzz: ?Fuzz = null,
thin_film: ?ThinFilm = null,
/// A sheet with no inside, such as a leaf or a soap film: light passing
/// through is tinted but not bent.
thin_walled: bool = false,
/// Draws back faces too, lit from their own side.
double_sided: bool = false,
/// Darkens 1 m grid lines, in world space, for judging distance and speed.
grid: bool = false,
/// Changes all of the above per pixel, as the game's own shader says.
shader: ?SurfaceShader = null,

/// Whether it is drawn with the transparent things, far to near, after everything solid.
pub fn isTransparent(material: *const Material) bool {
    return material.blend or material.letsLightThrough();
}

/// Whether light passes through it, bent and tinted; see `Transmission`.
pub fn letsLightThrough(material: *const Material) bool {
    const transmission = material.transmission orelse return false;
    return transmission.weight.value > 0;
}

/// Whether a coat, fuzz, or thin film shows.
pub fn hasLayers(material: *const Material) bool {
    if (material.coat) |coat| if (coat.weight.value > 0) return true;
    if (material.fuzz) |fuzz| if (fuzz.weight.value > 0) return true;
    if (material.thin_film) |film| if (film.weight.value > 0) return true;
    return false;
}

/// Whether its base or coat may be smoother somewhere than `roughness`. An
/// image counts as smooth, as its values are not known here.
pub fn canMirror(material: *const Material, roughness: f32) bool {
    if (isSmoother(material.specular_roughness, roughness)) return true;
    const coat = material.coat orelse return false;
    return coat.weight.value > 0 and isSmoother(coat.roughness, roughness);
}

fn isSmoother(value: Value, roughness: f32) bool {
    return roughness > 0 and (value.value < roughness or value.image != null);
}

/// White and rough, with a grid that shows no material was given.
pub const default: Material = .{ .base_color = .gray(1), .specular_roughness = .of(1), .grid = true };

test "a surface can mirror by a smooth base, a smooth coat that shows, or an image of either" {
    const image: Image = .{ .texture = undefined };
    try std.testing.expect(canMirror(&.{ .specular_roughness = .of(0.29) }, 0.3));
    try std.testing.expect(!canMirror(&.{ .specular_roughness = .of(0.3) }, 0.3));
    try std.testing.expect(canMirror(&.{ .specular_roughness = .{ .value = 1, .image = image } }, 0.3));
    try std.testing.expect(canMirror(&.{ .specular_roughness = .of(1), .coat = .{ .roughness = .of(0) } }, 0.3));
    try std.testing.expect(!canMirror(&.{ .specular_roughness = .of(1), .coat = .{ .weight = .of(0), .roughness = .of(0) } }, 0.3));
    try std.testing.expect(!canMirror(&.{ .specular_roughness = .{ .value = 0, .image = image } }, 0));
}
