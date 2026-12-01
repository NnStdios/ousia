//! The 3D scene's per-frame constants, shared by the world and mesh
//! passes: the camera and the clustered dynamic lights, packed into one
//! buffer per frame in flight and read through device addresses.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const DynamicBuffer = @import("DynamicBuffer.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const DynamicLights = @import("../DynamicLights.zig");

const Mat4 = core.math.Mat4;

/// Owns the buffers; free with `deinit` once the GPU is done with them.
/// Main thread only.
pub const SceneConstants = @This();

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
    padding: u32 = 0,
};

/// Where each array starts in the buffer; the shader reads them as structs, so keep them 16-byte aligned.
const array_alignment = 16;

/// One per frame in flight, so the CPU never writes constants the GPU is still reading.
buffers: [FrameSync.frames_in_flight]DynamicBuffer = @splat(.init(.{ .storage_buffer = true, .shader_device_address = true })),

/// Frees the buffers. The GPU must be done with them.
pub fn deinit(constants: *SceneConstants, context: *const Context, allocator: *GpuAllocator) void {
    for (&constants.buffers) |*buffer| buffer.deinit(context, allocator);
}

/// Writes the scene seen through `view` (world to view space) and
/// `projection` (a `Mat4.perspective`), lit by `lights` and scaled by
/// `brightness`, into frame `frame_index`'s buffer, which the GPU must be done with, and returns
/// the scene's device address.
pub fn write(
    constants: *SceneConstants,
    context: *const Context,
    allocator: *GpuAllocator,
    frame_index: usize,
    view: Mat4,
    projection: Mat4,
    lights: *const DynamicLights,
    brightness: f32,
) DynamicBuffer.Error!vk.DeviceAddress {
    const light_bytes = std.mem.sliceAsBytes(lights.lights.items);
    const cluster_bytes = std.mem.sliceAsBytes(lights.clusters);
    const index_bytes = std.mem.sliceAsBytes(lights.indices.items);
    const lights_offset = std.mem.alignForward(usize, @sizeOf(Scene), array_alignment);
    const clusters_offset = std.mem.alignForward(usize, lights_offset + light_bytes.len, array_alignment);
    const indices_offset = std.mem.alignForward(usize, clusters_offset + cluster_bytes.len, array_alignment);
    const size = indices_offset + index_bytes.len;

    const buffer = &constants.buffers[frame_index];
    const mapped = try buffer.reserve(context, allocator, size);
    const base = context.device.api().getBufferDeviceAddress(&.{ .buffer = buffer.handle });
    const scale: DynamicLights.Projection = .fromPerspective(projection);
    const scene: Scene = .{
        .view_projection = view.mul(projection),
        .view = view,
        .camera = cameraPosition(view),
        .lights = base + lights_offset,
        .clusters = base + clusters_offset,
        .light_indices = base + indices_offset,
        .projection_scale = .{ scale.scale_x, scale.scale_y },
        .slice_scale = DynamicLights.slice_scale,
        .slice_bias = DynamicLights.slice_bias,
        .brightness = brightness,
    };
    @memcpy(mapped[0..@sizeOf(Scene)], std.mem.asBytes(&scene));
    @memcpy(mapped[lights_offset..][0..light_bytes.len], light_bytes);
    @memcpy(mapped[clusters_offset..][0..cluster_bytes.len], cluster_bytes);
    @memcpy(mapped[indices_offset..][0..index_bytes.len], index_bytes);
    return base;
}

/// Where the camera of `view` (a rotation and translation) sits: row
/// vectors, so the world origin lands at -eye * rotation.
fn cameraPosition(view: Mat4) [4]f32 {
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
    std.debug.assert(@offsetOf(Scene, "view") == 64 and @offsetOf(Scene, "lights") == 144 and @offsetOf(Scene, "projection_scale") == 168 and @sizeOf(Scene) == 192);
}

test "the camera position comes back out of its view matrix" {
    const eye: core.math.Vec3 = .{ .x = 3, .y = -2, .z = 7 };
    const view = Mat4.lookTo(eye, core.math.Vec3.normalized(.{ .x = 1, .y = 0.5, .z = -2 }), .{ .x = 0, .y = 1, .z = 0 });
    const position = cameraPosition(view);
    try std.testing.expectApproxEqAbs(eye.x, position[0], 1e-5);
    try std.testing.expectApproxEqAbs(eye.y, position[1], 1e-5);
    try std.testing.expectApproxEqAbs(eye.z, position[2], 1e-5);
}
