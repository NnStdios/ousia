//! What `shaders/reflection_rays.slang` reads of the things its rays meet:
//! plain data, written for each scene and frame.

const std = @import("std");
const vk = @import("vulkan");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;

/// What a ray asks for; an instance is met only by rays asking for its kind.
/// Must match `mask_moving` and the rest in `shaders/reflection_rays.slang`.
pub const Mask = packed struct(u8) {
    /// Solid parts of what moves, which reflections show.
    moving: bool = false,
    /// What hides moving things.
    blocker: bool = false,
    /// Parts of moving things that let light through.
    moving_glass: bool = false,
    /// The map's surfaces that let light through.
    map_glass: bool = false,
    padding: u4 = 0,
};

/// Must match `TracedScene` in `shaders/reflection_rays.slang`.
pub const TracedScene = extern struct {
    structure: vk.DeviceAddress,
    distance_max: f32,
    roughness_max: f32,
    bounces: u32,
    /// The glass there is any of, a `Mask`.
    glass_masks: u32,
    things: vk.DeviceAddress,
    parts: vk.DeviceAddress,
    lights: vk.DeviceAddress,
};

/// What an instance's custom index names. Must match `TracedThing` in
/// `shaders/reflection_rays.slang`.
pub const TracedThing = extern struct {
    /// Its `MeshPass.DrawData`.
    draw: vk.DeviceAddress,
    vertices: vk.DeviceAddress,
    indices: vk.DeviceAddress,
    /// Of its `TracedPart`s, one for each geometry.
    first_part: u32,
    /// Of the `DynamicLights.GpuLight`s reaching it.
    first_light: u32,
    light_count: u32,
    padding: u32 = 0,
};

/// Must match `TracedPart` in `shaders/reflection_rays.slang`.
pub const TracedPart = extern struct {
    material: MaterialConstants,
    first_index: u32,
    padding: u32 = 0,
    /// For glass: what one front face lets through.
    tint: [3]f32 = @splat(1),
    padding_2: f32 = 0,
    /// For glass: what the inside takes, per metre.
    absorption: [3]f32 = @splat(0),
    padding_3: f32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(TracedScene) == 48 and @offsetOf(TracedScene, "things") == 24);
    std.debug.assert(@sizeOf(TracedThing) == 40 and @offsetOf(TracedThing, "first_part") == 24);
    std.debug.assert(@sizeOf(TracedPart) == 112 and @offsetOf(TracedPart, "tint") == 80 and @offsetOf(TracedPart, "absorption") == 96);
}

test "masks are the bits the shader asks for" {
    try std.testing.expectEqual(1, @as(u8, @bitCast(Mask{ .moving = true })));
    try std.testing.expectEqual(2, @as(u8, @bitCast(Mask{ .blocker = true })));
    try std.testing.expectEqual(4, @as(u8, @bitCast(Mask{ .moving_glass = true })));
    try std.testing.expectEqual(8, @as(u8, @bitCast(Mask{ .map_glass = true })));
}
