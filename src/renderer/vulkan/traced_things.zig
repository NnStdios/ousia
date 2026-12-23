//! What `shaders/reflection_rays.slang` reads of the things its rays meet:
//! plain data, written for each scene and frame.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const DrawList = @import("../DrawList.zig");

const Mat4 = core.math.Mat4;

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

/// Whether `part` of a mesh of `index_count` indices is drawn whole and
/// solid, holes cut by an alpha cutoff left out of account.
pub fn isSolid(part: DrawList.Part, index_count: u32) bool {
    if (part.index_count == 0 or @as(u64, part.first_index) + part.index_count > index_count) return false;
    return !part.material.isTransparent();
}

/// `structure` placed by `transform`, met by rays asking for `mask`, a hit
/// naming it `index`. Rays meet only front faces unless it is `double_sided`.
pub fn instanceOf(transform: Mat4, structure: vk.DeviceAddress, index: u24, mask: Mask, double_sided: bool) vk.AccelerationStructureInstanceKHR {
    const flags: vk.GeometryInstanceFlagsKHR = .{ .triangle_facing_cull_disable_khr = double_sided };
    return .{
        .transform = instanceTransform(transform),
        .instance_custom_index_and_mask = .{ .instance_custom_index = index, .mask = @bitCast(mask) },
        .instance_shader_binding_table_record_offset_and_flags = .{ .instance_shader_binding_table_record_offset = 0, .flags = @intCast(flags.toInt()) },
        .acceleration_structure_reference = structure,
    };
}

/// `Mat4` moves row vectors and Vulkan's column ones, so it is transposed.
fn instanceTransform(transform: Mat4) vk.TransformMatrixKHR {
    const m = transform.m;
    return .{ .matrix = .{
        .{ m[0], m[4], m[8], m[12] },
        .{ m[1], m[5], m[9], m[13] },
        .{ m[2], m[6], m[10], m[14] },
    } };
}

/// Room for `count` of something and some more, so it is not made anew for
/// each one added.
pub fn grownCapacity(count: u32, min: u32) u32 {
    return @max(std.math.ceilPowerOfTwoAssert(u32, @max(count, 1)), min);
}

/// Scratch memory smaller than this is never given back.
const scratch_kept = 1 << 20;

/// Whether `size` bytes of scratch memory do where `needed` are: enough, and
/// not left over from building something far larger once.
pub fn fitsScratch(size: u64, needed: u64) bool {
    return size >= needed and (size <= scratch_kept or size / 8 <= needed);
}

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

test "an instance is placed where its transform moves the mesh" {
    const transform = Mat4.fromQuat(.fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, 0.7)).mul(.fromScale(.{ .x = 2, .y = 2, .z = 2 })).mul(.fromTranslation(.{ .x = 1, .y = -3, .z = 5 }));
    const point: core.math.Vec3 = .{ .x = 0.3, .y = 1.1, .z = -0.4 };
    const moved = transform.transformPoint(point);
    const rows = instanceOf(transform, 0, 0, .{ .moving = true }, false).transform.matrix;
    for (rows, [_]f32{ moved.x, moved.y, moved.z }) |row, expected| {
        try std.testing.expectApproxEqAbs(expected, row[0] * point.x + row[1] * point.y + row[2] * point.z + row[3], 1e-5);
    }
}

test "an instance names its thing and what it is, and shows its back only if double-sided" {
    const instance = instanceOf(.identity, 0x1234, 77, .{ .blocker = true }, true);
    try std.testing.expectEqual(77 | 2 << 24, @as(u32, @bitCast(instance.instance_custom_index_and_mask)));
    try std.testing.expectEqual(1 << 24, @as(u32, @bitCast(instance.instance_shader_binding_table_record_offset_and_flags)));
    try std.testing.expectEqual(0x1234, instance.acceleration_structure_reference);
    try std.testing.expectEqual(0, instanceOf(.identity, 0, 0, .{}, false).instance_shader_binding_table_record_offset_and_flags.flags);
}

test "rays meet solid and masked parts inside the mesh, not those seen through" {
    try std.testing.expect(isSolid(.{ .first_index = 3, .index_count = 6 }, 9));
    try std.testing.expect(isSolid(.{ .first_index = 0, .index_count = 9, .material = &.{ .alpha_cutoff = 0.5 } }, 9));
    try std.testing.expect(!isSolid(.{ .first_index = 6, .index_count = 6 }, 9));
    try std.testing.expect(!isSolid(.{ .first_index = 0, .index_count = 0 }, 9));
    try std.testing.expect(!isSolid(.{ .first_index = 0, .index_count = 9, .material = &.{ .blend = true } }, 9));
    try std.testing.expect(!isSolid(.{ .first_index = 0, .index_count = 9, .material = &.{ .transmission = .{} } }, 9));
}

test "structures grow by doubling" {
    try std.testing.expectEqual(32, grownCapacity(1, 32));
    try std.testing.expectEqual(32, grownCapacity(32, 32));
    try std.testing.expectEqual(64, grownCapacity(33, 32));
}

test "scratch memory is made anew when too small, or far too large" {
    try std.testing.expect(!fitsScratch(1000, 1001));
    try std.testing.expect(fitsScratch(scratch_kept, 1));
    try std.testing.expect(fitsScratch(8 << 20, 1 << 20));
    try std.testing.expect(!fitsScratch(100 << 20, 1 << 20));
}
