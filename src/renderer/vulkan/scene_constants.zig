//! One view of a 3D scene, shared by the world and mesh passes: the camera,
//! the clustered dynamic lights, the reflection probes, and the layer
//! tables, read through device addresses.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const FrameArena = @import("FrameArena.zig");
const DynamicLights = @import("../DynamicLights.zig");
const ReflectionProbeList = @import("ReflectionProbeList.zig");
const LayerTables = @import("LayerTables.zig");
const LightShadowPass = @import("LightShadowPass.zig");
const SunShadowPass = @import("SunShadowPass.zig");

const Mat4 = core.math.Mat4;

/// Must match `Scene` in `shaders/scene.slang`.
const Scene = extern struct {
    view_projection: Mat4,
    view: Mat4,
    /// The camera's world position in xyz.
    camera: [4]f32,
    lights: vk.DeviceAddress,
    clusters: vk.DeviceAddress,
    light_indices: vk.DeviceAddress,
    projection_scale: [2]f32,
    slice_scale: f32,
    slice_bias: f32,
    /// Multiplies everything the scene draws; see `DrawList.Backdrop`.
    brightness: f32,
    /// See `DrawList.time_seconds`.
    time: f32,
    reflection_probes: vk.DeviceAddress,
    reflection_probe_count: u32,
    /// 1 when `sky` is set.
    has_sky: u32,
    layer_tables: LayerTables.Addresses,
    /// `SkyPass.lightAddress`; 0 without a sky.
    sky: vk.DeviceAddress,
    /// See `SunShadowPass.ForScene`, for all of these.
    sun_shadows: vk.DeviceAddress,
    sun_shadow_filter: u32,
    moving_shadows: u32,
    /// A `traced_things.TracedScene`; 0 when no rays are traced.
    traced: vk.DeviceAddress,
    /// 1 when `traced` is set.
    has_traced: u32,
    /// How many 4-byte words after this the ground fogs are; 0 without.
    ground_fogs: u32,
    /// See `LightShadowPass.ForScene`, for all of these.
    light_shadows: vk.DeviceAddress,
    light_shadow_filter: u32,
    moving_light_shadows: u32,
    /// From `SurfaceDrawing.writeOverlays`; 0 without overlays.
    overlays: vk.DeviceAddress,
};

/// Where each array starts in the memory; the shader reads them as structs, so keep them 16-byte aligned.
const array_alignment = 16;

/// Writes the scene seen through `view` (world to view space) and
/// `projection` (a `Mat4.perspective`), lit by `lights`, reflecting `probes`,
/// its layered materials reading `layer_tables`, under the sky at `sky` (0
/// for none) with its suns' `shadows` and the lights' `light_shadows`, mirroring what is in the
/// `traced_things.TracedScene` at `traced` (0 for nothing), scaled by
/// `brightness`, and `time` seconds in, for this frame, and returns its device
/// address. `fogs` is a `GroundFogs` of `shaders/ground_fogs.slang` for what
/// blends to be seen through, or empty for none. `overlays` is from
/// `SurfaceDrawing.writeOverlays`.
pub fn write(arena: *FrameArena, view: Mat4, projection: Mat4, lights: *const DynamicLights, probes: []const ReflectionProbeList.GpuProbe, layer_tables: LayerTables.Addresses, sky: vk.DeviceAddress, shadows: SunShadowPass.ForScene, light_shadows: LightShadowPass.ForScene, traced: vk.DeviceAddress, overlays: vk.DeviceAddress, fogs: []const u8, brightness: f32, time: f32) FrameArena.Error!vk.DeviceAddress {
    const light_bytes = std.mem.sliceAsBytes(lights.lights.items);
    const cluster_bytes = std.mem.sliceAsBytes(lights.clusters);
    const index_bytes = std.mem.sliceAsBytes(lights.indices.items);
    const probe_bytes = std.mem.sliceAsBytes(probes);
    const lights_offset = std.mem.alignForward(usize, @sizeOf(Scene), array_alignment);
    const clusters_offset = std.mem.alignForward(usize, lights_offset + light_bytes.len, array_alignment);
    const indices_offset = std.mem.alignForward(usize, clusters_offset + cluster_bytes.len, array_alignment);
    const probes_offset = std.mem.alignForward(usize, indices_offset + index_bytes.len, array_alignment);
    const fogs_offset = std.mem.alignForward(usize, probes_offset + probe_bytes.len, array_alignment);

    const piece = try arena.alloc(fogs_offset + fogs.len);
    const scale: DynamicLights.Projection = .fromPerspective(projection);
    const scene: Scene = .{
        .view_projection = view.mul(projection),
        .view = view,
        .camera = cameraPosition(view),
        .lights = piece.address + lights_offset,
        .clusters = piece.address + clusters_offset,
        .light_indices = piece.address + indices_offset,
        .projection_scale = .{ scale.scale_x, scale.scale_y },
        .slice_scale = DynamicLights.slice_scale,
        .slice_bias = DynamicLights.slice_bias,
        .brightness = brightness,
        .time = time,
        .reflection_probes = piece.address + probes_offset,
        .reflection_probe_count = @intCast(probes.len),
        .layer_tables = layer_tables,
        .sky = sky,
        .has_sky = @intFromBool(sky != 0),
        .sun_shadows = shadows.address,
        .sun_shadow_filter = shadows.filter,
        .moving_shadows = @intFromBool(shadows.moving),
        .traced = traced,
        .has_traced = @intFromBool(traced != 0),
        .ground_fogs = if (fogs.len == 0) 0 else @intCast(fogs_offset / @sizeOf(u32)),
        .light_shadows = light_shadows.address,
        .light_shadow_filter = light_shadows.filter,
        .moving_light_shadows = @intFromBool(light_shadows.moving),
        .overlays = overlays,
    };
    @memcpy(piece.bytes[0..@sizeOf(Scene)], std.mem.asBytes(&scene));
    @memcpy(piece.bytes[lights_offset..][0..light_bytes.len], light_bytes);
    @memcpy(piece.bytes[clusters_offset..][0..cluster_bytes.len], cluster_bytes);
    @memcpy(piece.bytes[indices_offset..][0..index_bytes.len], index_bytes);
    @memcpy(piece.bytes[probes_offset..][0..probe_bytes.len], probe_bytes);
    @memcpy(piece.bytes[fogs_offset..][0..fogs.len], fogs);
    return piece.address;
}

/// Where the camera of `view` (a rotation and translation) sits, in xyz: row
/// vectors, so the world origin lands at -eye * rotation.
pub fn cameraPosition(view: Mat4) [4]f32 {
    const m = view.m;
    const t = [3]f32{ m[12], m[13], m[14] };
    return .{
        -(t[0] * m[0] + t[1] * m[1] + t[2] * m[2]),
        -(t[0] * m[4] + t[1] * m[5] + t[2] * m[6]),
        -(t[0] * m[8] + t[1] * m[9] + t[2] * m[10]),
        0,
    };
}

comptime {
    std.debug.assert(@offsetOf(Scene, "view") == 64 and @offsetOf(Scene, "lights") == 144 and @offsetOf(Scene, "projection_scale") == 168 and @offsetOf(Scene, "reflection_probes") == 192 and @offsetOf(Scene, "layer_tables") == 208 and @offsetOf(Scene, "sky") == 224 and @offsetOf(Scene, "sun_shadows") == 232 and @offsetOf(Scene, "traced") == 248 and @offsetOf(Scene, "ground_fogs") == 260 and @offsetOf(Scene, "light_shadows") == 264 and @offsetOf(Scene, "overlays") == 280 and @sizeOf(Scene) == 288);
}

test "the camera position comes back out of its view matrix" {
    const eye: core.math.Vec3 = .{ .x = 3, .y = -2, .z = 7 };
    const view = Mat4.lookTo(eye, core.math.Vec3.normalized(.{ .x = 1, .y = 0.5, .z = -2 }), .{ .x = 0, .y = 1, .z = 0 });
    const position = cameraPosition(view);
    try std.testing.expectApproxEqAbs(eye.x, position[0], 1e-5);
    try std.testing.expectApproxEqAbs(eye.y, position[1], 1e-5);
    try std.testing.expectApproxEqAbs(eye.z, position[2], 1e-5);
}
