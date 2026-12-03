//! A sky drawn behind the 3D scene and lighting it: a physically based
//! atmosphere (Hillaire 2020) around a sun, or an image. Plain data; set with
//! `Renderer.setSky`. Distances are in km, scattering and absorption per km,
//! light in the units of map lights (a white surface facing a sun of
//! illuminance E shows E / pi). The defaults are Earth's clear sky at noon.

const std = @import("std");
const core = @import("core");
const Texture = @import("Texture.zig");

const Vec3 = core.math.Vec3;

pub const Sky = @This();

/// Unit length, toward the sun; below the horizon is night.
sun_direction: Vec3 = Vec3.normalized(.{ .x = 0.45, .y = 0.8, .z = -0.35 }),
/// Linear RGB light from the sun above the atmosphere, as a Blender Sun's
/// strength (W/m^2): 3 to 5 is daylight. The atmosphere tints and dims it.
sun_illuminance: [3]f32 = @splat(3),
/// The sun's disc as seen from the ground, degrees (the real sun is about 0.53).
sun_angular_diameter_degrees: f32 = 0.53,
/// Distance from the planet's centre to the ground, km.
planet_radius: f32 = 6360,
/// Height of the top of the atmosphere above the ground, km.
atmosphere_height: f32 = 100,
/// Air scattering per colour, per km at the ground; what makes skies blue.
rayleigh_scattering: [3]f32 = .{ 5.802e-3, 13.558e-3, 33.1e-3 },
/// Height at which the air thins to 1/e of the ground's, km.
rayleigh_height: f32 = 8,
/// Haze scattering per km at the ground; more is a whiter, hazier sky.
mie_scattering: f32 = 3.996e-3,
/// Haze absorption per km at the ground; more darkens the haze.
mie_absorption: f32 = 4.4e-4,
/// Height at which the haze thins to 1/e of the ground's, km.
mie_height: f32 = 1.2,
/// How strongly haze scatters forward, -1 to 1: higher is a brighter glow around the sun.
mie_anisotropy: f32 = 0.8,
/// Ozone absorption per colour, per km at the middle of its layer; what
/// keeps the sky blue at sunset.
ozone_absorption: [3]f32 = .{ 0.65e-3, 1.881e-3, 0.085e-3 },
/// Height of the middle of the ozone layer, and the layer's thickness, km.
ozone_height: f32 = 25,
ozone_thickness: f32 = 30,
/// Linear RGB colour of the planet's ground below the horizon.
ground_albedo: [3]f32 = @splat(0.3),
/// Height of the scene's origin above the ground, km.
view_height: f32 = 0.2,
/// Null draws the atmosphere; otherwise this equirectangular image (from
/// `Renderer.createTexture`, linear HDR, +Y up, its middle column facing +Z)
/// is the sky, times `image_tint`, and the sun is only drawn by its light.
/// Must stay alive while it is the sky.
image: ?Texture = null,
/// Linear RGB multiplier of `image`.
image_tint: [3]f32 = @splat(1),

/// Whether drawing `next` after `previous` remakes the atmosphere's
/// height tables, not only what depends on the sun.
pub fn changesAtmosphere(previous: Sky, next: Sky) bool {
    var a = previous;
    var b = next;
    a.sun_direction = .zero;
    b.sun_direction = .zero;
    a.sun_illuminance = @splat(0);
    b.sun_illuminance = @splat(0);
    a.sun_angular_diameter_degrees = 0;
    b.sun_angular_diameter_degrees = 0;
    a.image = null;
    b.image = null;
    a.image_tint = @splat(0);
    b.image_tint = @splat(0);
    return !std.meta.eql(a, b);
}

test "only the atmosphere's own parameters remake its tables" {
    const noon: Sky = .{};
    var dusk = noon;
    dusk.sun_direction = .{ .x = 0, .y = 0.05, .z = 1 };
    dusk.sun_illuminance = .{ 3, 2, 1 };
    try std.testing.expect(!changesAtmosphere(noon, dusk));
    var hazy = noon;
    hazy.mie_scattering *= 4;
    try std.testing.expect(changesAtmosphere(noon, hazy));
}
