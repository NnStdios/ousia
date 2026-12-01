//! How a 3D surface looks: OpenPBR's inputs under its names, units, and
//! defaults, those the renderer draws so far.

const core = @import("core");
const SurfaceShader = @import("SurfaceShader.zig");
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
/// Compared with `alpha_cutoff`.
geometry_opacity: Value = .of(1),
geometry_normal: Normal = .{},
/// Turns the mesh's tangent: radians, counter-clockwise as seen from outside.
geometry_tangent_rotation: f32 = 0,
/// Pixels with opacity below this are not drawn; 0 draws them all.
alpha_cutoff: f32 = 0,
/// Draws back faces too, lit from their own side.
double_sided: bool = false,
/// Darkens 1 m grid lines, in world space, for judging distance and speed.
grid: bool = false,
/// Changes all of the above per pixel, as the game's own shader says.
shader: ?SurfaceShader = null,

/// White and rough, with a grid that shows no material was given.
pub const default: Material = .{ .base_color = .gray(1), .specular_roughness = .of(1), .grid = true };
