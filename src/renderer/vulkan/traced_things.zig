//! What `shaders/reflection_rays.slang` reads of the things its rays meet:
//! plain data, written for each scene and frame.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const GpuProbe = @import("ReflectionProbeList.zig").GpuProbe;
const LightmapSlots = @import("WorldPass.zig").LightmapSlots;
const Range = @import("TriangleBuilds.zig").Range;
const DrawList = @import("../DrawList.zig");
const DynamicLights = @import("../DynamicLights.zig");
const Material = @import("../Material.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;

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
    /// The rest of the map, which reflections show; then no blocker is needed.
    map: bool = false,
    padding: u3 = 0,
};

/// Must match `TracedScene` in `shaders/reflection_rays.slang`.
pub const TracedScene = extern struct {
    structure: vk.DeviceAddress,
    distance_max: f32,
    roughness_max: f32,
    /// 0 mirrors nothing.
    bounces: u32,
    /// The glass and map there is any of for reflections, a `Mask`.
    masks: u32,
    things: vk.DeviceAddress,
    parts: vk.DeviceAddress,
    lights: vk.DeviceAddress,
    /// 1 when rays find the shadows of lights.
    shades_lights: u32,
    /// 1 when they find what is seen through glass.
    bends_glass: u32,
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
    /// 1 for the map, which has no `draw`.
    is_map: u32 = 0,
};

/// Must match `TracedPart` in `shaders/reflection_rays.slang`.
pub const TracedPart = extern struct {
    material: MaterialConstants,
    first_index: u32,
    bits: Bits,
    /// Of its `Glass`, as is `absorption`.
    tint: [3]f32,
    /// See `WorldPass.LightmapSlots`, for both; 0 for all but the map.
    lightmap: u32,
    absorption: [3]f32,
    sky_lightmaps: u32,

    /// Must match `part_is_glass` and the rest there.
    pub const Bits = packed struct(u32) {
        is_glass: bool = false,
        tints_from_behind: bool = false,
        is_frosted: bool = false,
        padding: u29 = 0,
    };

    /// `range` of a mesh, of `material`, whose constants are `constants`.
    pub fn of(range: Range, material: *const Material, constants: MaterialConstants, lightmaps: LightmapSlots) TracedPart {
        const glass: Glass = .of(material);
        return .{
            .material = constants,
            .first_index = range.first_index,
            .bits = .{ .is_glass = range.kind == .glass, .tints_from_behind = glass.tints_from_behind, .is_frosted = range.kind == .glass and material.specular_roughness.value >= glass_roughness_max },
            .tint = glass.tint,
            .lightmap = lightmaps.lightmap,
            .absorption = glass.absorption,
            .sky_lightmaps = lightmaps.sky_lightmaps,
        };
    }
};

/// Glass as rough as this is frosted: rays, which see only sharp things, stop
/// at it. Must match `traced_roughness_max` in `shaders/glass.slang`.
pub const glass_roughness_max: f32 = 0.1;

/// What light crossing glass loses: images on its colour and weight, what its
/// murk shows of the light in front, and what its faces reflect are left out.
pub const Glass = struct {
    /// For a sheet that shows both its sides, whose back faces tint as well.
    tints_from_behind: bool = false,
    /// What one front face lets through.
    tint: [3]f32,
    /// What the inside takes, per metre.
    absorption: [3]f32 = @splat(0),

    pub const none: Glass = .{ .tint = @splat(1) };

    /// As `tintOf` in `shaders/glass.slang` tints what is behind it.
    pub fn of(material: *const Material) Glass {
        const transmission = material.transmission orelse return .none;
        const opacity = material.geometry_opacity.value;
        const passed = opacity * transmission.weight.value;
        const color = transmission.color.value;
        const depth = transmission.depth.value;
        var glass: Glass = .none;
        glass.tints_from_behind = material.thin_walled and material.double_sided;
        const colors_inside = depth > 0 and !material.thin_walled;
        for (&glass.tint, &glass.absorption, color) |*tint, *absorption, c| {
            tint.* = 1 - opacity + passed * if (colors_inside) 1 else c;
            if (colors_inside) absorption.* = -@log(@max(c, color_min)) / depth;
        }
        if (colors_inside) glass.keepScattered(transmission, depth);
        return glass;
    }

    /// Gives back what light scattered on in murky glass still brings: only
    /// what turns back is lost. As `tintOf` there does, for a short way.
    fn keepScattered(glass: *Glass, transmission: Material.Transmission, depth: f32) void {
        const turned_back = std.math.clamp(0.5 * (1 - transmission.scatter_anisotropy.value), 0, 1);
        var scattering: [3]f32 = undefined;
        var lowest: f32 = 0;
        for (&scattering, glass.absorption, transmission.scatter.value) |*s, extinction, scatter| {
            s.* = @max(scatter, 0) / depth;
            lowest = @min(lowest, extinction - s.*);
        }
        for (&glass.absorption, scattering) |*absorption, s| absorption.* = @max(absorption.* + turned_back * s - s - lowest, 0);
    }

    /// As `mediumOf` there, so that the logarithm is finite.
    const color_min = 1e-4;
};

/// How rays meet triangles of `material` at `first_index..first_index +
/// index_count` of a mesh of `mesh_index_count` indices: null for those
/// outside it, and for those only blended by opacity.
pub fn rangeOf(first_index: u32, index_count: u32, material: *const Material, mesh_index_count: u32) ?Range {
    if (index_count == 0 or @as(u64, first_index) + index_count > mesh_index_count) return null;
    if (material.isTransparent() and !material.letsLightThrough()) return null;
    return .{
        .first_index = first_index,
        .index_count = index_count,
        .kind = if (material.letsLightThrough()) .glass else if (material.alpha_cutoff > 0) .cut_out else .solid,
    };
}

/// `box` with all that a ray reaching `distance` could see it from.
pub fn seenFrom(box: Aabb, distance: f32) Aabb {
    const margin: Vec3 = .{ .x = distance, .y = distance, .z = distance };
    return .{ .min = box.min.sub(margin), .max = box.max.add(margin) };
}

/// Counts a moving thing for each of `probes` whose box it is seen from
/// (`seenFrom`), as a surface in that box may mirror it.
pub fn countFor(probes: []GpuProbe, seen_from: Aabb) void {
    const min = [3]f32{ seen_from.min.x, seen_from.min.y, seen_from.min.z };
    const max = [3]f32{ seen_from.max.x, seen_from.max.y, seen_from.max.z };
    for (probes) |*probe| {
        const meets = for (min, max, probe.box_min, probe.box_max) |low, high, probe_low, probe_high| {
            if (low > probe_high or high < probe_low) break false;
        } else true;
        if (meets) probe.moving_count += 1;
    }
}

/// The most lights a hit on a moving thing is lit by.
pub const lights_max = 8;
/// The most a hit on the map is lit by, all of it sharing them.
pub const map_lights_max = 32;

/// The nearest of `lights` to the middle of `box` that reach it, at most
/// `picked.len`, in `picked`, however they stand to the camera.
pub fn pickLights(lights: []const DrawList.Light, box: Aabb, picked: []*const DrawList.Light) []*const DrawList.Light {
    const center = box.min.add(box.max).scale(0.5);
    var count: usize = 0;
    for (lights) |*light| {
        if (!seenFrom(box, light.range).contains(light.position)) continue;
        var at = count;
        while (at > 0 and distanceSquared(picked[at - 1].position, center) > distanceSquared(light.position, center)) at -= 1;
        if (at == picked.len) continue;
        count = @min(count + 1, picked.len);
        var i = count - 1;
        while (i > at) : (i -= 1) picked[i] = picked[i - 1];
        picked[at] = light;
    }
    return picked[0..count];
}

fn distanceSquared(a: Vec3, b: Vec3) f32 {
    const offset = a.sub(b);
    return offset.dot(offset);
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
    std.debug.assert(@sizeOf(TracedScene) == 56 and @offsetOf(TracedScene, "things") == 24);
    std.debug.assert(@sizeOf(TracedThing) == 40 and @offsetOf(TracedThing, "first_part") == 24);
    std.debug.assert(@sizeOf(TracedPart) == 112 and @offsetOf(TracedPart, "bits") == 76 and @offsetOf(TracedPart, "lightmap") == 92 and @offsetOf(TracedPart, "sky_lightmaps") == 108);
}

test "masks are the bits the shader asks for" {
    try std.testing.expectEqual(1, @as(u8, @bitCast(Mask{ .moving = true })));
    try std.testing.expectEqual(2, @as(u8, @bitCast(Mask{ .blocker = true })));
    try std.testing.expectEqual(4, @as(u8, @bitCast(Mask{ .moving_glass = true })));
    try std.testing.expectEqual(8, @as(u8, @bitCast(Mask{ .map_glass = true })));
    try std.testing.expectEqual(16, @as(u8, @bitCast(Mask{ .map = true })));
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

test "rays meet solid, cut-out, and glass parts inside the mesh, not those only blended" {
    const solid: Range = .{ .first_index = 3, .index_count = 6 };
    try std.testing.expectEqual(solid, rangeOf(3, 6, &.{}, 9).?);
    try std.testing.expectEqual(.cut_out, rangeOf(3, 6, &.{ .alpha_cutoff = 0.5 }, 9).?.kind);
    try std.testing.expectEqual(.glass, rangeOf(0, 9, &.{ .transmission = .{} }, 9).?.kind);
    try std.testing.expectEqual(.glass, rangeOf(0, 9, &.{ .blend = true, .transmission = .{} }, 9).?.kind);
    try std.testing.expectEqual(null, rangeOf(6, 6, &.{}, 9));
    try std.testing.expectEqual(null, rangeOf(0, 0, &.{}, 9));
    try std.testing.expectEqual(null, rangeOf(0, 9, &.{ .blend = true }, 9));
}

fn expectNear(expected: [3]f32, actual: [3]f32) !void {
    for (expected, actual) |e, a| try std.testing.expectApproxEqAbs(e, a, 1e-5);
}

test "thin glass tints at its faces, thick glass by the way inside" {
    const red: Material.Transmission = .{ .color = .{ .value = .{ 1, 0.25, 0 } } };
    const pane: Glass = .of(&.{ .transmission = red });
    try expectNear(.{ 1, 0.25, 0 }, pane.tint);
    try expectNear(@splat(0), pane.absorption);
    // A metre of it takes what 10 cm do, ten times over.
    var deep = red;
    deep.depth = .of(0.1);
    const block: Glass = .of(&.{ .transmission = deep });
    try expectNear(@splat(1), block.tint);
    try std.testing.expectApproxEqAbs(0.25, @exp(-block.absorption[1] * 0.1), 1e-5);
    try std.testing.expect(std.math.isFinite(block.absorption[2]));
    // Thin-walled glass has no inside.
    try expectNear(.{ 1, 0.25, 0 }, Glass.of(&.{ .transmission = deep, .thin_walled = true }).tint);
    // Where it is half open, half the light goes by untouched.
    try expectNear(.{ 1, 0.625, 0.5 }, Glass.of(&.{ .transmission = red, .geometry_opacity = .of(0.5) }).tint);
    // What scatters instead of going through is lost.
    var frosted = red;
    frosted.weight = .of(0.5);
    try expectNear(.{ 0.5, 0.125, 0 }, Glass.of(&.{ .transmission = frosted }).tint);
}

test "murky glass loses only the light it turns back" {
    const color: [3]f32 = .{ 0.6, 0.45, 0.3 };
    var murky: Material.Transmission = .{ .color = .{ .value = color }, .depth = .of(0.05), .scatter = .gray(0.5) };
    const even: Glass = .of(&.{ .transmission = murky });
    murky.scatter_anisotropy = .of(1);
    const onward: Glass = .of(&.{ .transmission = murky });
    for (color, even.absorption, onward.absorption) |c, with_turned_back, with_none| {
        const extinction = -@log(c) / 0.05;
        try std.testing.expectApproxEqAbs(extinction - 5, with_turned_back, 1e-3);
        try std.testing.expectApproxEqAbs(extinction - 10, with_none, 1e-3);
    }
    // More scattered than is lost: none is made up.
    murky.scatter = .gray(4);
    for (Glass.of(&.{ .transmission = murky }).absorption) |absorption| try std.testing.expect(absorption >= 0);
}

test "only a sheet showing both sides tints from behind" {
    try std.testing.expect(Glass.of(&.{ .transmission = .{}, .thin_walled = true, .double_sided = true }).tints_from_behind);
    try std.testing.expect(!Glass.of(&.{ .transmission = .{}, .double_sided = true }).tints_from_behind);
    try std.testing.expect(!Glass.of(&.{ .transmission = .{}, .thin_walled = true }).tints_from_behind);
}

test "a thing counts for the probes whose boxes rays could see it from" {
    const box: Aabb = .{ .min = .{ .x = 0, .y = 0, .z = 0 }, .max = .{ .x = 1, .y = 2, .z = 1 } };
    var probes: [4]GpuProbe = undefined;
    // Around it, 9 m away, 11 m away, and away only along Y.
    for (&probes, [_][2][3]f32{
        .{ @splat(-5), @splat(5) },
        .{ .{ 10, 0, 0 }, .{ 20, 5, 5 } },
        .{ .{ -20, 0, 0 }, .{ -11, 5, 5 } },
        .{ .{ -5, 13, -5 }, .{ 5, 20, 5 } },
    }) |*probe, ends| probe.* = .{ .position = @splat(0), .blend_distance = 0, .box_min = ends[0], .cube = 0, .box_max = ends[1], .last_level = 0, .ambient = @splat(0) };
    countFor(&probes, seenFrom(box, 10));
    countFor(&probes, seenFrom(box, 10));
    for ([_]u32{ 2, 2, 0, 0 }, probes) |expected, probe| try std.testing.expectEqual(expected, probe.moving_count);
}

test "a hit gets the nearest lights that reach it, nearest first" {
    const box: Aabb = .fromCenterHalf(.zero, .{ .x = 0.5, .y = 1, .z = 0.5 });
    var lights: [lights_max + 4]DrawList.Light = undefined;
    // Farther and farther, but listed the farthest first.
    for (&lights, 0..) |*light, i| light.* = .{ .position = .{ .x = 0, .y = 0, .z = @floatFromInt(lights.len - i) }, .intensity = 1, .range = 50 };
    lights[lights.len - 1].range = 0.4;
    var picked: [lights_max]*const DrawList.Light = undefined;
    const kept = pickLights(&lights, box, &picked);
    try std.testing.expectEqual(lights_max, kept.len);
    // The nearest does not reach it.
    for (kept, 0..) |light, i| try std.testing.expectEqual(@as(f32, @floatFromInt(i + 2)), light.position.z);
    try std.testing.expectEqual(0, pickLights(lights[lights.len - 1 ..], box, &picked).len);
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
