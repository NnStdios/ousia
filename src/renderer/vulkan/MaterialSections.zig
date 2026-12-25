//! The parts of a material only some have, as the scene shaders read them
//! from the frame's memory: push constants have no room for them. Written
//! per draw, and only for materials that have one: transparent ones and
//! those with layers, a subsurface, or relief.

const std = @import("std");
const ImageSlot = @import("MaterialConstants.zig").ImageSlot;
const Textures = @import("Textures.zig");
const Material = @import("../Material.zig");
const GlassDetail = @import("../GlassDetail.zig");
const Mesh = @import("../Mesh.zig");
const core = @import("core");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const DrawList = @import("../DrawList.zig");
const OrientedBox = DrawList.OrientedBox;

/// Must match `Sections` in `shaders/material_sections.slang`. Plain data.
pub const MaterialSections = extern struct {
    /// Transmission's colour, and its weight.
    transmission: [4]f32,
    /// Transmission's scatter colour, and its anisotropy.
    scatter: [4]f32,
    /// Transmission's depth, dispersion scale, and Abbe number.
    detail: [3]f32,
    bits: Bits,
    /// Indexed by `Images`' fields.
    images: [8]ImageSlot,
    glass: Glass,
    peel: Peel,
    layers: Layers,
    subsurface: Subsurface,
    /// The images of `Material.horizons_even` and `Material.horizons_odd`.
    relief: [2]ImageSlot,
    /// How many `flat_sides` there are.
    flat_side_count: u32 = 0,
    /// The `DrawList.FlatSide`s of glass, in the world; 0 for none.
    flat_sides: u64 = 0,

    /// `material`'s sections, seen through `glass` and kept to `peel`, giving
    /// up parts with distance as `detail` and the material's own override say.
    /// A destroyed image reads as absent and sets `stale`, for the caller to log once.
    pub fn init(material: *const Material, textures: *const Textures, glass: Glass, peel: Peel, detail: GlassDetail, stale: *bool) MaterialSections {
        const transmission = material.transmission orelse Material.Transmission{ .weight = .of(0) };
        var images: [8]ImageSlot = @splat(.{});
        const inputs = [_]?Material.Image{
            transmission.weight.image,
            transmission.color.image,
            transmission.depth.image,
            transmission.scatter.image,
            transmission.scatter_anisotropy.image,
            transmission.dispersion_scale.image,
            transmission.dispersion_abbe_number.image,
        };
        for (images[0..inputs.len], inputs) |*slot, image| slot.* = .of(image, textures, stale);
        const color = transmission.color.value;
        const scatter = transmission.scatter.value;
        var seen = glass;
        seen.detail = .of(material.glass_detail.apply(detail));
        return .{
            .transmission = .{ color[0], color[1], color[2], transmission.weight.value },
            .scatter = .{ scatter[0], scatter[1], scatter[2], transmission.scatter_anisotropy.value },
            .detail = .{ transmission.depth.value, transmission.dispersion_scale.value, transmission.dispersion_abbe_number.value },
            .bits = .{
                .thin_walled = material.thin_walled,
                .weight_channel = channelBits(transmission.weight),
                .depth_channel = channelBits(transmission.depth),
                .scatter_anisotropy_channel = channelBits(transmission.scatter_anisotropy),
                .dispersion_scale_channel = channelBits(transmission.dispersion_scale),
                .abbe_number_channel = channelBits(transmission.dispersion_abbe_number),
            },
            .images = images,
            .glass = seen,
            .peel = peel,
            .layers = .init(material, textures, stale),
            .subsurface = .init(material, textures, stale),
            .relief = .{ .of(material.horizons_even.image, textures, stale), .of(material.horizons_odd.image, textures, stale) },
        };
    }

    /// Whether draws of `material` need sections written: transparent
    /// ones all do, so their shaders never check for none, and those with
    /// layers or a subsurface, or with relief if `shades_relief`.
    pub fn has(material: *const Material, shades_relief: bool) bool {
        return material.isTransparent() or material.hasLayers() or material.scattersInside() or (shades_relief and material.hasRelief());
    }
};

/// The coat, fuzz, and thin film, read by the detailed shaders where
/// `MaterialConstants`' bits say a material has them. Must match `Layers`
/// in `shaders/material_sections.slang`.
pub const Layers = extern struct {
    /// Colour and weight.
    coat: [4]f32,
    /// Roughness, anisotropy, IOR, and darkening.
    coat_detail: [4]f32,
    /// Colour and weight.
    fuzz: [4]f32,
    /// Fuzz roughness; thin film weight, thickness in micrometres, and IOR.
    film: [4]f32,
    /// The coat tangent's turn, as its cosine and sine.
    coat_turn: [2]f32,
    coat_normal_scale: f32,
    bits: LayerBits,
    /// Indexed by `LayerImages`' fields.
    images: [16]ImageSlot,

    /// `material`'s layers, each absent one of weight 0. A destroyed image
    /// reads as absent and sets `stale`.
    pub fn init(material: *const Material, textures: *const Textures, stale: *bool) Layers {
        const coat = material.coat orelse Material.Coat{ .weight = .of(0) };
        const fuzz = material.fuzz orelse Material.Fuzz{ .weight = .of(0) };
        const film = material.thin_film orelse Material.ThinFilm{ .weight = .of(0) };
        var images: [16]ImageSlot = @splat(.{});
        const inputs: [@typeInfo(LayerImages).@"enum".field_names.len]?Material.Image = .{
            coat.weight.image,    coat.color.image,     coat.roughness.image, coat.roughness_anisotropy.image,
            coat.ior.image,       coat.darkening.image, coat.normal.image,    coat.tangent.image,
            fuzz.weight.image,    fuzz.color.image,     fuzz.roughness.image, film.weight.image,
            film.thickness.image, film.ior.image,
        };
        for (images[0..inputs.len], inputs) |*slot, image| slot.* = .of(image, textures, stale);
        return .{
            .coat = .{ coat.color.value[0], coat.color.value[1], coat.color.value[2], coat.weight.value },
            .coat_detail = .{ coat.roughness.value, coat.roughness_anisotropy.value, coat.ior.value, coat.darkening.value },
            .fuzz = .{ fuzz.color.value[0], fuzz.color.value[1], fuzz.color.value[2], fuzz.weight.value },
            .film = .{ fuzz.roughness.value, film.weight.value, film.thickness.value, film.ior.value },
            .coat_turn = .{ @cos(coat.tangent.rotation), @sin(coat.tangent.rotation) },
            .coat_normal_scale = coat.normal.scale,
            .bits = .{
                .coat_weight_channel = channelBits(coat.weight),
                .coat_roughness_channel = channelBits(coat.roughness),
                .coat_anisotropy_channel = channelBits(coat.roughness_anisotropy),
                .coat_ior_channel = channelBits(coat.ior),
                .coat_darkening_channel = channelBits(coat.darkening),
                .fuzz_weight_channel = channelBits(fuzz.weight),
                .fuzz_roughness_channel = channelBits(fuzz.roughness),
                .film_weight_channel = channelBits(film.weight),
                .film_thickness_channel = channelBits(film.thickness),
                .film_ior_channel = channelBits(film.ior),
            },
            .images = images,
        };
    }
};

/// Each layer value's channel. Must match the constants in `shaders/material_sections.slang`.
const LayerBits = packed struct(u32) {
    coat_weight_channel: u2,
    coat_roughness_channel: u2,
    coat_anisotropy_channel: u2,
    coat_ior_channel: u2,
    coat_darkening_channel: u2,
    fuzz_weight_channel: u2,
    fuzz_roughness_channel: u2,
    film_weight_channel: u2,
    film_thickness_channel: u2,
    film_ior_channel: u2,
    padding: u12 = 0,
};

/// The order of `Layers.images`; must match `shaders/material_sections.slang`.
const LayerImages = enum {
    coat_weight,
    coat_color,
    coat_roughness,
    coat_anisotropy,
    coat_ior,
    coat_darkening,
    coat_normal,
    coat_tangent,
    fuzz_weight,
    fuzz_color,
    fuzz_roughness,
    film_weight,
    film_thickness,
    film_ior,
};

/// How light scatters inside, read by the subsurface shaders and by games'.
/// Must match `Subsurface` in `shaders/material_sections.slang`.
pub const Subsurface = extern struct {
    /// Colour and weight.
    color: [4]f32,
    /// Each colour's share of the radius, and the radius, m.
    radius: [4]f32,
    anisotropy: f32,
    bits: SubsurfaceBits,
    padding: [2]u32 = @splat(0),
    /// Indexed by `SubsurfaceImages`' fields.
    images: [8]ImageSlot,

    /// `material`'s, of weight 0 when it has none. A destroyed image reads as absent and sets `stale`.
    pub fn init(material: *const Material, textures: *const Textures, stale: *bool) Subsurface {
        const from = material.subsurface orelse Material.Subsurface{ .weight = .of(0) };
        var images: [8]ImageSlot = @splat(.{});
        const inputs: [@typeInfo(SubsurfaceImages).@"enum".field_names.len]?Material.Image = .{
            from.weight.image, from.color.image, from.radius.image, from.radius_scale.image, from.scatter_anisotropy.image,
        };
        for (images[0..inputs.len], inputs) |*slot, image| slot.* = .of(image, textures, stale);
        const color = from.color.value;
        const scale = from.radius_scale.value;
        return .{
            .color = .{ color[0], color[1], color[2], from.weight.value },
            .radius = .{ scale[0], scale[1], scale[2], from.radius.value },
            .anisotropy = from.scatter_anisotropy.value,
            .bits = .{
                .weight_channel = channelBits(from.weight),
                .radius_channel = channelBits(from.radius),
                .anisotropy_channel = channelBits(from.scatter_anisotropy),
            },
            .images = images,
        };
    }
};

/// Each subsurface value's channel. Must match the constants in `shaders/material_sections.slang`.
const SubsurfaceBits = packed struct(u32) {
    weight_channel: u2,
    radius_channel: u2,
    anisotropy_channel: u2,
    padding: u26 = 0,
};

/// The order of `Subsurface.images`; must match `shaders/material_sections.slang`.
const SubsurfaceImages = enum {
    weight,
    color,
    radius,
    radius_scale,
    scatter_anisotropy,
};

/// Which of a transparent draw's fragments are drawn, by depth images of
/// the scene and of layers peeled from it (see `GlassPass`): each a
/// descriptor slot, 0 for none. Must match `Peel` in `shaders/material_sections.slang`.
pub const Peel = extern struct {
    /// Only fragments nearer than this one's are drawn.
    farther: u32 = 0,
    /// Only fragments farther than this one's are drawn.
    nearer: u32 = 0,
    /// Only fragments at this one's depth are drawn.
    layer: u32 = 0,
    /// Only fragments not hidden by this one's depth are drawn, for draws
    /// into targets without the scene's depth. Back faces hidden by it are
    /// drawn at its depth instead.
    scene: u32 = 0,
};

/// What glass reads of the frame: the scene behind it, copied as it was
/// just before, and its own back faces. Must match `Glass` in `shaders/material_sections.slang`.
pub const Glass = extern struct {
    /// Where the scene is drawn in the target, as `vk.Viewport` has it: x, y, width, height.
    viewport: [4]f32 = .{ 0, 0, 1, 1 },
    /// One over the target's width and height in pixels.
    inverse_size: [2]f32 = .{ 1, 1 },
    /// Maps the layer's normalised depth to what its depth target holds: `min + depth * scale`.
    depth_min: f32 = 0,
    depth_scale: f32 = 1,
    /// Descriptor slots of the copy of the scene behind, its depth, and the
    /// glass's back faces; 0 when there is no copy, which draws glass as a tint.
    behind: u32 = 0,
    behind_depth: u32 = 0,
    back: u32 = 0,
    /// The smallest level of `behind`.
    behind_last_level: f32 = 0,
    /// The pixels the glass covers, x0, y0, x1, y1: its back faces are
    /// drawn only there.
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    /// Wavelengths dispersive glass is followed at; 1 disperses nothing.
    spectrum_samples: u32 = 1,
    /// Across the piece drawn, its box's diagonal, in metres, which
    /// `GlassDetail`'s distances are for; 0 keeps its every part at any distance.
    piece_size: f32 = 0,
    /// Past this view depth, m, glass over `rect` was drawn before this.
    far: f32 = 0,
    /// Descriptor slot of how much of each smaller level of `behind` is left
    /// in it (`GlassChain.Cover`); 0 when all of it is.
    coverage: u32 = 0,
    /// What the glass is in, for glass tinting what is behind it with no
    /// copy: how far a view ray crosses it stands in for its back faces.
    box: Box = .{},
    detail: Detail = .{},
};

/// Where glass gives up the parts `GlassDetail` steps through in its
/// shader. Must match `Glass` in `shaders/material_sections.slang`.
pub const Detail = extern struct {
    /// Apparent metres, for dispersion, trace, and refraction, the last unused.
    start: [4]f32 = @splat(never),
    /// One over the metres each takes to give its part up.
    inverse_fade: [4]f32 = @splat(0),

    /// Past any distance; the shader reads it as off.
    const never = 1e30;
    /// A cut's: given up within a hair of its start.
    const sudden = 1e30;

    pub fn of(detail: GlassDetail) Detail {
        var result: Detail = .{};
        for ([_]GlassDetail.Step{ detail.dispersion, detail.trace, detail.refraction }, 0..) |step, i| {
            switch (step.mode) {
                .off => {},
                .cut => {
                    result.start[i] = step.distance;
                    result.inverse_fade[i] = sudden;
                },
                .fade => {
                    result.start[i] = step.distance;
                    result.inverse_fade[i] = if (step.fade > 0) 1 / step.fade else sudden;
                },
            }
        }
        return result;
    }
};

/// `sides` of a mesh placed by `transform`, in `buffer`.
pub fn placedSides(sides: []const DrawList.FlatSide, transform: Mat4, buffer: *[Mesh.flat_sides_max]DrawList.FlatSide) []const DrawList.FlatSide {
    const placed = buffer[0..sides.len];
    for (placed, sides) |*to, from| {
        const normal: core.math.Vec3 = .{ .x = from[0], .y = from[1], .z = from[2] };
        const turned = transform.transformDir(normal).normalized();
        to.* = .{ turned.x, turned.y, turned.z, turned.dot(transform.transformPoint(normal.scale(from[3]))) };
    }
    return placed;
}

/// A box in the world, turned any way. Must match `Glass` in `shaders/material_sections.slang`.
pub const Box = extern struct {
    /// Its middle; the last is unused.
    center: [4]f32 = @splat(0),
    /// From its middle to the middle of a face, along each of its axes; the
    /// last of each is unused. All zero for no box.
    axes: [3][4]f32 = @splat(@splat(0)),

    /// `box` placed by `transform`.
    pub fn of(box: Aabb, transform: Mat4) Box {
        return .ofOriented(.ofAabb(box), transform);
    }

    /// `box` placed by `transform`.
    pub fn ofOriented(box: OrientedBox, transform: Mat4) Box {
        const center = transform.transformPoint(box.center);
        var result: Box = .{ .center = .{ center.x, center.y, center.z, 0 } };
        for (&result.axes, box.half_axes) |*axis, half| {
            const placed = transform.transformDir(half);
            axis.* = .{ placed.x, placed.y, placed.z, 0 };
        }
        return result;
    }
};

/// Must match the constants in `shaders/material_sections.slang`.
const Bits = packed struct(u32) {
    thin_walled: bool,
    weight_channel: u2,
    depth_channel: u2,
    scatter_anisotropy_channel: u2,
    dispersion_scale_channel: u2,
    abbe_number_channel: u2,
    padding: u21 = 0,
};

fn channelBits(value: Material.Value) u2 {
    return @intCast(@backingInt(value.channel));
}

comptime {
    std.debug.assert(@sizeOf(Glass) == 176 and @offsetOf(Glass, "box") == 80 and @offsetOf(Glass, "detail") == 144);
    std.debug.assert(@offsetOf(MaterialSections, "images") == 48 and @offsetOf(MaterialSections, "glass") == 64);
    std.debug.assert(@offsetOf(MaterialSections, "peel") == 240 and @offsetOf(MaterialSections, "layers") == 256);
    std.debug.assert(@offsetOf(Layers, "coat_turn") == 64 and @offsetOf(Layers, "images") == 80 and @sizeOf(Layers) == 112);
    std.debug.assert(@offsetOf(MaterialSections, "subsurface") == 368 and @offsetOf(Subsurface, "images") == 48 and @sizeOf(Subsurface) == 64);
    std.debug.assert(@offsetOf(MaterialSections, "relief") == 432 and @offsetOf(MaterialSections, "flat_sides") == 440 and @sizeOf(MaterialSections) == 448);
}

test "a placed box's axes reach its faces, turned and scaled with it" {
    const box: Aabb = .{ .min = .{ .x = 1, .y = -1, .z = -2 }, .max = .{ .x = 3, .y = 1, .z = 2 } };
    // A quarter turn about +y, doubled, then moved 10 along +x.
    const transform: Mat4 = .{ .m = .{ 0, 0, -2, 0, 0, 2, 0, 0, 2, 0, 0, 0, 10, 0, 0, 1 } };
    const placed: Box = .of(box, transform);
    try std.testing.expectEqualSlices(f32, &.{ 10, 0, -4, 0 }, &placed.center);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0, -2, 0 }, &placed.axes[0]);
    try std.testing.expectEqualSlices(f32, &.{ 0, 2, 0, 0 }, &placed.axes[1]);
    try std.testing.expectEqualSlices(f32, &.{ 4, 0, 0, 0 }, &placed.axes[2]);
}

test "only transparent and layered materials, and those with a subsurface, have sections" {
    try std.testing.expect(!MaterialSections.has(&.{}, true));
    try std.testing.expect(!MaterialSections.has(&.{ .transmission = .{ .weight = .of(0) } }, true));
    try std.testing.expect(!MaterialSections.has(&.{ .coat = .{ .weight = .of(0) }, .thin_film = .{ .weight = .of(0) } }, true));
    try std.testing.expect(MaterialSections.has(&.{ .blend = true }, true));
    try std.testing.expect(MaterialSections.has(&.{ .transmission = .{} }, true));
    try std.testing.expect(MaterialSections.has(&.{ .thin_film = .{} }, true));
    try std.testing.expect(MaterialSections.has(&.{ .subsurface = .{} }, true));
    try std.testing.expect(!MaterialSections.has(&.{ .subsurface = .{ .weight = .of(0) } }, true));
    const image: Material.Image = .{ .texture = undefined };
    const wall: Material = .{ .horizons_even = .{ .image = image }, .horizons_odd = .{ .image = image } };
    try std.testing.expect(MaterialSections.has(&wall, true) and !MaterialSections.has(&wall, false));
}
