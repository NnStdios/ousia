//! A sky drawn behind the 3D scene and lighting it: a stack of layers the
//! game orders freely, drawn back to front (`layers[0]` is the farthest).
//! An atmosphere (Hillaire 2020) dims what is behind it and adds the light
//! it scatters from every sun; an image covers what is behind it by its
//! opacity; a sun adds its disc. Every sun lights the scene, dimmed by the
//! layers in front of it. Plain data; set with `Renderer.setSky`. Distances
//! are in km, scattering and absorption per km, light in the units of map
//! lights (a white surface facing a sun of illuminance E shows E / pi). The
//! default is Earth's clear sky at noon.

const std = @import("std");
const core = @import("core");
const Texture = @import("Texture.zig");

const Vec3 = core.math.Vec3;

pub const Sky = @This();

/// The most layers a sky holds.
pub const layers_max = 8;

/// The most suns that cast shadows at once; see `drawable`.
pub const shadowed_suns_max = 4;

/// `layers[0..layer_count]` are drawn, farthest first; see `active`.
layers: [layers_max]Layer = defaultLayers(),
layer_count: u8 = 2,
/// The scene's lightmap already holds this sky's light, as it is without
/// clouds: how spots answer the sky counts only as far as clouds hide it.
is_baked: bool = false,
/// Light that comes and goes at once, on top of it all; changing it costs next to nothing.
flash: Flash = .{},

/// Lightning: it lights everything that sees the sky, casts no shadows, and shows in clouds. The
/// default is none.
pub const Flash = struct {
    /// Linear RGB: the mean over the sky.
    light: [3]f32 = @splat(0),
    /// Unit length, toward where it is brightest: there the clouds' base is lit, and a bolt comes down from there.
    direction: Vec3 = .{ .x = 0, .y = 1, .z = 0 },
    /// How bright a bolt from there to the horizon is, 0 to 1; 0 is none.
    bolt: f32 = 0,
    /// Another shape of bolt for each, up to 65535.
    seed: u32 = 0,
};

pub const Layer = union(enum) {
    /// An unused slot.
    none,
    atmosphere: Atmosphere,
    image: Image,
    sun: Sun,
    clouds: Clouds,
};

/// The planet's air, scattering the light of every sun in the sky. A sky
/// holds at most one; the renderer draws only the first.
pub const Atmosphere = struct {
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
};

/// An equirectangular image around the scene.
pub const Image = struct {
    /// From `Renderer.createTexture`, linear HDR, +Y up, its middle column
    /// facing +Z, with its full mip chain (`sky_image.mipChain`): the sky's
    /// light is measured from a small level. Must stay alive while it is
    /// in the sky.
    texture: Texture,
    /// Linear RGB multiplier.
    tint: [3]f32 = @splat(1),
    /// How much it covers what is behind it, 0 to 1.
    opacity: f32 = 1,
    /// Turns the image in the world, degrees; see `rotationOf`.
    yaw_degrees: f32 = 0,
    pitch_degrees: f32 = 0,
    roll_degrees: f32 = 0,
    /// Draws it from the mip level its size on screen calls for, picked
    /// from the view direction so the wrap-around has no seam. Off always
    /// draws the full-size image, which shimmers where the image is drawn
    /// smaller than it is (small reflection captures).
    mipmaps: bool = true,

    /// See `rotationOf`.
    pub fn rotation(image: Image) [3][3]f32 {
        return rotationOf(image.yaw_degrees, image.pitch_degrees, image.roll_degrees);
    }
};

/// A layer of clouds over the whole scene, lit by the suns behind it, whose
/// light it dims. It lights the scene evenly, as clouds of its cover do on
/// average: no shadow of a single cloud passes over the ground.
pub const Clouds = struct {
    /// How much of the sky they cover: 0 is none, 1 all of it.
    cover: f32 = 0.5,
    /// How thick they are, as an optical depth: 5 is a thin veil with the
    /// sun showing through, 20 a grey day, 60 rain about to fall.
    optical_depth: f32 = 20,
    /// Of their undersides above the scene's origin, km.
    height: f32 = 1.5,
    /// How much of the suns' colour they take on, 0 to 1: real ones all of
    /// it, less keeps them grey under a sun coloured for its look.
    sun_color_share: f32 = 1,
    /// Multiplies the light they give the scene, but not how they look: eyes
    /// get used to a grey day, a picture that is always exposed alike does not.
    light_gain: f32 = 1,
    /// How far they have drifted, km along x and z. Changing only this is
    /// nearly free and lights nothing anew, so it may change every frame.
    drift: [2]f32 = .{ 0, 0 },
};

/// A sun: a disc drawn in the sky and a light on the scene.
pub const Sun = struct {
    /// Unit length, toward the sun; below the horizon an atmosphere hides it.
    direction: Vec3 = Vec3.normalized(.{ .x = 0.45, .y = 0.8, .z = -0.35 }),
    /// Linear RGB light from the sun before any layer in front of it, as a
    /// Blender Sun's strength (W/m^2): 3 to 5 is daylight.
    illuminance: [3]f32 = @splat(3),
    /// The disc as seen from the ground, degrees (the real sun is about
    /// 0.53). Does not change how soft its shadows are; `SunShadows.filter` does.
    angular_diameter_degrees: f32 = 0.53,
    /// How it lights the scene. Its disc, and the light an atmosphere
    /// scatters from it, are the same for all.
    use: Use = .unbaked_only,
    /// It is also in the scene's lightmap, whose light then dims outdoors
    /// where clouds in front of this sun do. Lamps baked outdoors dim with it.
    baked: bool = false,

    pub const Use = enum {
        /// Lights directly, without shadows, only what has no baked light:
        /// for a sun already in the scene's bake, or a scene without one. Free.
        unbaked_only,
        /// Lights everything as a broad glow in the sky, through what the
        /// bake found each spot sees of it: no shadows, but dark indoors, and
        /// about a quarter dimmer than direct light. Free.
        soft,
        /// Lights everything directly, with shadows. The costly one: each
        /// such sun has shadow maps of its own and is sampled by every lit pixel.
        shadowed,
    };
};

fn defaultLayers() [layers_max]Layer {
    var layers: [layers_max]Layer = @splat(.none);
    layers[0] = .{ .atmosphere = .{} };
    layers[1] = .{ .sun = .{} };
    return layers;
}

/// The layers drawn, farthest first.
pub fn active(sky: *const Sky) []const Layer {
    return sky.layers[0..sky.layer_count];
}

/// The sky's atmosphere, if it has one.
pub fn atmosphere(sky: Sky) ?Atmosphere {
    for (sky.active()) |layer| switch (layer) {
        .atmosphere => |a| return a,
        else => {},
    };
    return null;
}

/// `sky` as it can be drawn: the shadowed suns past `shadowed_suns_max`, or
/// all of them without `shadows`, are soft instead.
pub fn drawable(sky: Sky, shadows: bool) Sky {
    var result = sky;
    var shadowed: u32 = 0;
    for (result.layers[0..result.layer_count]) |*layer| {
        if (layer.* != .sun or layer.sun.use != .shadowed) continue;
        if (!shadows or shadowed == shadowed_suns_max) layer.sun.use = .soft else shadowed += 1;
    }
    return result;
}

/// Whether any sun is to cast shadows.
pub fn hasShadowedSun(sky: Sky) bool {
    for (sky.active()) |layer| if (castsShadows(layer)) return true;
    return false;
}

/// Which of the shadowed suns layer `index` is, counted from the farthest;
/// null when it is not one. `sky` must be `drawable`.
pub fn shadowSlot(sky: *const Sky, index: usize) ?u32 {
    if (!castsShadows(sky.layers[index])) return null;
    var slot: u32 = 0;
    for (sky.layers[0..index]) |layer| slot += @intFromBool(castsShadows(layer));
    std.debug.assert(slot < shadowed_suns_max);
    return slot;
}

fn castsShadows(layer: Layer) bool {
    return layer == .sun and layer.sun.use == .shadowed;
}

/// Whether drawing `next` after `previous` remakes the atmosphere's
/// height tables, not only what depends on the suns.
pub fn changesAtmosphere(previous: Sky, next: Sky) bool {
    const b = next.atmosphere() orelse return false;
    const a = previous.atmosphere() orelse return true;
    return !std.meta.eql(a, b);
}

/// Whether `next` lights and looks as `previous`, but for where its clouds are and its flash.
pub fn onlyDrifts(previous: Sky, next: Sky) bool {
    var moved = previous;
    moved.flash = next.flash;
    for (moved.layers[0..moved.layer_count], next.layers[0..moved.layer_count]) |*layer, wanted| {
        if (layer.* == .clouds and wanted == .clouds) layer.clouds.drift = wanted.clouds.drift;
    }
    return std.meta.eql(moved, next);
}

/// The matrix turning a direction in an image into the world, rows first:
/// yaw about +Y times pitch about +X times roll about +Z, so roll turns the
/// image first and yaw last. Angles in degrees.
pub fn rotationOf(yaw_degrees: f32, pitch_degrees: f32, roll_degrees: f32) [3][3]f32 {
    const yaw = std.math.degreesToRadians(yaw_degrees);
    const pitch = std.math.degreesToRadians(pitch_degrees);
    const roll = std.math.degreesToRadians(roll_degrees);
    const about_y: [3][3]f32 = .{ .{ @cos(yaw), 0, @sin(yaw) }, .{ 0, 1, 0 }, .{ -@sin(yaw), 0, @cos(yaw) } };
    const about_x: [3][3]f32 = .{ .{ 1, 0, 0 }, .{ 0, @cos(pitch), -@sin(pitch) }, .{ 0, @sin(pitch), @cos(pitch) } };
    const about_z: [3][3]f32 = .{ .{ @cos(roll), -@sin(roll), 0 }, .{ @sin(roll), @cos(roll), 0 }, .{ 0, 0, 1 } };
    return multiply(multiply(about_y, about_x), about_z);
}

/// `matrix` (rows first) times `v`.
pub fn rotate(matrix: [3][3]f32, v: Vec3) Vec3 {
    return .{
        .x = matrix[0][0] * v.x + matrix[0][1] * v.y + matrix[0][2] * v.z,
        .y = matrix[1][0] * v.x + matrix[1][1] * v.y + matrix[1][2] * v.z,
        .z = matrix[2][0] * v.x + matrix[2][1] * v.y + matrix[2][2] * v.z,
    };
}

fn multiply(a: [3][3]f32, b: [3][3]f32) [3][3]f32 {
    var out: [3][3]f32 = undefined;
    for (0..3) |row| {
        for (0..3) |column| out[row][column] = a[row][0] * b[0][column] + a[row][1] * b[1][column] + a[row][2] * b[2][column];
    }
    return out;
}

const testing = std.testing;

test "only the atmosphere's own parameters remake its tables" {
    const noon: Sky = .{};
    var dusk = noon;
    dusk.layers[1].sun.direction = .{ .x = 1, .y = 0.05, .z = 0 };
    dusk.layers[1].sun.illuminance = .{ 3, 2, 1 };
    try testing.expect(!noon.changesAtmosphere(dusk));
    var hazy = noon;
    hazy.layers[0].atmosphere.mie_scattering *= 4;
    try testing.expect(noon.changesAtmosphere(hazy));
}

test "clouds that only drift leave the light as it is" {
    var sky: Sky = .{ .layer_count = 3 };
    sky.layers[2] = .{ .clouds = .{} };
    var later = sky;
    later.layers[2].clouds.drift = .{ 3, 1 };
    later.flash.light = @splat(1);
    try testing.expect(sky.onlyDrifts(later));
    later.layers[2].clouds.cover = 0.6;
    try testing.expect(!sky.onlyDrifts(later));
    try testing.expect(!sky.onlyDrifts(.{}));
}

test "a sky gaining an atmosphere remakes the tables, losing one does not" {
    const with: Sky = .{};
    var without: Sky = .{};
    without.layers[0] = .{ .sun = .{} };
    without.layer_count = 1;
    try testing.expect(without.changesAtmosphere(with));
    try testing.expect(!with.changesAtmosphere(without));
}

test "an image's yaw, pitch, and roll turn its directions, roll first" {
    const forward = rotate(rotationOf(90, 0, 0), .{ .x = 0, .y = 0, .z = 1 });
    try testing.expectApproxEqAbs(1, forward.x, 1e-6);
    try testing.expectApproxEqAbs(0, forward.z, 1e-6);
    const up = rotate(rotationOf(0, 90, 0), .{ .x = 0, .y = 1, .z = 0 });
    try testing.expectApproxEqAbs(1, up.z, 1e-6);
    const right = rotate(rotationOf(0, 0, 90), .{ .x = 1, .y = 0, .z = 0 });
    try testing.expectApproxEqAbs(1, right.y, 1e-6);
    const turned_up = rotate(rotationOf(90, 90, 0), .{ .x = 0, .y = 1, .z = 0 });
    try testing.expectApproxEqAbs(1, turned_up.x, 1e-6);
}

fn testSuns(uses: []const Sun.Use) Sky {
    var sky: Sky = .{ .layers = @splat(.none), .layer_count = @intCast(uses.len) };
    for (sky.layers[0..uses.len], uses) |*layer, use| layer.* = .{ .sun = .{ .use = use } };
    return sky;
}

test "suns past the cap, or all without shadows, turn soft and nothing else changes" {
    const sky = testSuns(&.{ .shadowed, .unbaked_only, .shadowed, .shadowed, .soft, .shadowed, .shadowed });
    const capped = testSuns(&.{ .shadowed, .unbaked_only, .shadowed, .shadowed, .soft, .shadowed, .soft });
    try testing.expectEqualDeep(capped, sky.drawable(true));
    const off = testSuns(&.{ .soft, .unbaked_only, .soft, .soft, .soft, .soft, .soft });
    try testing.expectEqualDeep(off, sky.drawable(false));
}

test "shadow slots count shadowed suns in layer order" {
    const sky = testSuns(&.{ .soft, .shadowed, .unbaked_only, .shadowed });
    try testing.expectEqual(null, sky.shadowSlot(0));
    try testing.expectEqual(0, sky.shadowSlot(1));
    try testing.expectEqual(null, sky.shadowSlot(2));
    try testing.expectEqual(1, sky.shadowSlot(3));
}
