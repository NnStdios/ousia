//! The parts of a material only some have, as the scene shaders read them
//! from the frame's memory: push constants have no room for them. Written
//! per draw, and only for materials that have one.

const std = @import("std");
const ImageSlot = @import("MaterialConstants.zig").ImageSlot;
const Textures = @import("Textures.zig");
const Material = @import("../Material.zig");
const core = @import("core");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const OrientedBox = @import("../DrawList.zig").OrientedBox;

/// Must match `Sections` in `shaders/glass.slang`. Plain data.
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

    /// `material`'s sections, seen through `glass` and kept to `peel`. A
    /// destroyed image reads as absent and sets `stale`, for the caller to log once.
    pub fn init(material: *const Material, textures: *const Textures, glass: Glass, peel: Peel, stale: *bool) MaterialSections {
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
            .glass = glass,
            .peel = peel,
        };
    }

    /// Whether draws of `material` need sections written: transparent
    /// ones all do, so their shaders never check for none.
    pub fn has(material: *const Material) bool {
        return material.isTransparent();
    }
};

/// Which of a transparent draw's fragments are drawn, by depth images of
/// the scene and of layers peeled from it (see `GlassPass`): each a
/// descriptor slot, 0 for none. Must match `Peel` in `shaders/glass.slang`.
pub const Peel = extern struct {
    /// Only fragments nearer than this one's are drawn.
    farther: u32 = 0,
    /// Only fragments farther than this one's are drawn.
    nearer: u32 = 0,
    /// Only fragments at this one's depth are drawn.
    layer: u32 = 0,
    /// Only fragments not hidden by this one's depth are drawn, for draws
    /// into targets without the scene's depth.
    scene: u32 = 0,
};

/// What glass reads of the frame: the scene behind it, copied as it was
/// just before, and its own back faces. Must match `Glass` in `shaders/glass.slang`.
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
    padding: [3]u32 = @splat(0),
    /// What the glass is in, for glass tinting what is behind it with no
    /// copy: how far a view ray crosses it stands in for its back faces.
    box: Box = .{},
};

/// A box in the world, turned any way. Must match `Glass` in `shaders/glass.slang`.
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

/// Must match the constants in `shaders/glass.slang`.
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
    std.debug.assert(@sizeOf(Glass) == 144 and @offsetOf(Glass, "box") == 80);
    std.debug.assert(@offsetOf(MaterialSections, "images") == 48 and @offsetOf(MaterialSections, "glass") == 64);
    std.debug.assert(@offsetOf(MaterialSections, "peel") == 208 and @sizeOf(MaterialSections) == 224);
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

test "only transparent materials have sections" {
    try std.testing.expect(!MaterialSections.has(&.{}));
    try std.testing.expect(!MaterialSections.has(&.{ .transmission = .{ .weight = .of(0) } }));
    try std.testing.expect(MaterialSections.has(&.{ .blend = true }));
    try std.testing.expect(MaterialSections.has(&.{ .transmission = .{} }));
}
