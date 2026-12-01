//! The Vulkan backend for one window: device context, surface, swapchain,
//! GPU memory, textures, meshes, pipelines, frames in flight, the 3D scene,
//! and the 2D batches drawn over it.
//! Rebuilds the swapchain when the window resizes or the driver reports it
//! stale, and skips drawing while minimised. Content is drawn straight into
//! the swapchain image, or, for `fixed` resolution, into an offscreen target
//! that a blit in the same command buffer scales into it.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const vk = @import("vulkan");
const shaders = @import("shaders");
const Context = @import("Context.zig");
const Swapchain = @import("Swapchain.zig");
const FrameSync = @import("FrameSync.zig");
const GpuTimers = @import("GpuTimers.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineCache = @import("PipelineCache.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Textures = @import("Textures.zig");
const DynamicBuffer = @import("DynamicBuffer.zig");
const RenderTarget = @import("RenderTarget.zig");
const DepthBuffer = @import("DepthBuffer.zig");
const Meshes = @import("Meshes.zig");
const MeshPass = @import("MeshPass.zig");
const SkinnedPass = @import("SkinnedPass.zig");
const SpritePass = @import("SpritePass.zig");
const SceneConstants = @import("SceneConstants.zig");
const WorldPass = @import("WorldPass.zig");
const Frustum = @import("../Frustum.zig");
const DynamicLights = @import("../DynamicLights.zig");
const barrier = @import("barrier.zig");
const Batcher2d = @import("../Batcher2d.zig");
const DrawList = @import("../DrawList.zig");
const Texture = @import("../Texture.zig");
const Mesh = @import("../Mesh.zig");
const scaling = @import("../scaling.zig");

const log = core.log;
const Mat4 = core.math.Mat4;

/// Heap-allocated (it holds the context's pointer-stable dispatch tables);
/// create with `create`, free with `destroy` before the window and Vulkan
/// library go. Main thread only.
pub const Backend = @This();

/// Startup failures; the reason is logged before returning.
pub const Error = Context.Error || Swapchain.Error || FrameSync.Error || PipelineCache.Error || Textures.Error || Meshes.Error || platform.Window.Error;

/// Texture creation failures; the reason is logged before returning.
pub const TextureError = Textures.Error;

/// Texture update failures; the reason is logged before returning.
pub const TextureUpdateError = Textures.UpdateError;

/// Mesh creation failures; the reason is logged before returning.
pub const MeshError = Meshes.Error;

/// Drawing failures that end rendering (device lost, out of memory, ...);
/// the reason is logged before returning.
pub const DrawError = error{GpuFailed} || std.mem.Allocator.Error || Swapchain.Error || Pipeline.Error || DynamicBuffer.Error || DepthBuffer.Error;

/// Where the backend keeps files between launches.
pub const Storage = struct {
    io: std.Io,
    /// The user data folder; null keeps nothing on disk.
    dir: ?std.Io.Dir,
};

gpa: std.mem.Allocator,
storage: Storage,
window: *platform.Window,
context: *Context,
surface: vk.SurfaceKHR,
/// Null while the window has no drawable area (minimised).
swapchain: ?Swapchain = null,
frames: FrameSync,
pipeline_cache: PipelineCache,
gpu_allocator: GpuAllocator,
textures: Textures,
meshes: Meshes,
mesh_pass: MeshPass = .{},
skinned_pass: SkinnedPass = .{},
sprite_pass: SpritePass = .{},
world_pass: WorldPass = .{},
scene_constants: SceneConstants = .{},
dynamic_lights: DynamicLights,
/// The most dynamic lights drawn at once; see `Renderer.setDynamicLightsMax`.
dynamic_lights_max: u32 = DynamicLights.lights_max,
batcher: Batcher2d,
/// One per frame in flight, so the CPU never writes vertices the GPU is still reading.
vertex_buffers: [FrameSync.frames_in_flight]DynamicBuffer = @splat(.init(.{ .vertex_buffer = true })),
/// Built with the first swapchain, since it needs the swapchain's format.
quad_pipeline: ?Pipeline = null,
/// Set when present or acquire reports the swapchain no longer matches,
/// or when `vsync` changes.
stale: bool = false,
/// Whether presenting waits for the display; see `Swapchain.choosePresentMode`.
vsync: bool = true,
/// Set once a draw list used a destroyed texture, so the warning is logged once.
warned_stale_texture: bool = false,
/// How content is placed in the window and drawn; see `scaling.Scaling`.
content_scaling: scaling.Scaling = .{},
/// The content-size image for `fixed` resolution; null while unused.
target: ?RenderTarget = null,
/// Sized to the image being drawn into; null until the first frame.
depth: ?DepthBuffer = null,
/// The size whose target could not be created, so it is not retried every frame.
failed_target: ?vk.Extent2D = null,
/// The best filter for blitting into the swapchain's format; null when it cannot be blitted.
blit_filter: ?vk.Filter = null,
warned_no_blit: bool = false,
warned_no_linear: bool = false,
/// Where the frame's time is reported; see `Renderer.setProfile`.
probe: core.FrameProfile.Probe = .{},
gpu_timers: GpuTimers,

/// Brings up Vulkan for `window`. `library`, `window`, and `storage.dir`
/// must outlive the backend; `gpa` owns it and its swapchain arrays.
pub fn create(gpa: std.mem.Allocator, storage: Storage, library: *const platform.VulkanLibrary, window: *platform.Window) Error!*Backend {
    const context = try Context.create(gpa, library, window.title);
    errdefer context.destroy(gpa);
    const instance = @intFromPtr(context.instance.handle);
    const surface: vk.SurfaceKHR = @fromBackingInt(@intCast(try window.createVulkanSurface(instance)));
    errdefer window.destroyVulkanSurface(instance, @backingInt(surface));
    var frames = try FrameSync.init(&context.device, context.gpu.queues.graphics);
    errdefer frames.deinit(&context.device);
    var pipeline_cache = try PipelineCache.init(gpa, storage.io, &context.device, .of(context.gpu.properties), storage.dir);
    errdefer pipeline_cache.deinit(&context.device);

    const backend = try gpa.create(Backend);
    errdefer gpa.destroy(backend);
    backend.* = .{
        .gpa = gpa,
        .storage = storage,
        .window = window,
        .context = context,
        .surface = surface,
        .frames = frames,
        .pipeline_cache = pipeline_cache,
        .gpu_allocator = .init(gpa, context),
        .textures = undefined,
        .meshes = undefined,
        .batcher = .init(gpa),
        .dynamic_lights = undefined,
        .gpu_timers = .init(gpa, context),
    };
    errdefer backend.gpu_timers.deinit(context);
    errdefer backend.gpu_allocator.deinit();
    backend.textures = try .init(gpa, context, &backend.gpu_allocator);
    errdefer backend.textures.deinit(context, &backend.gpu_allocator);
    backend.meshes = try .init(gpa);
    errdefer backend.meshes.deinit(context, &backend.gpu_allocator);
    backend.dynamic_lights = try .init(gpa);
    return backend;
}

/// Waits for the GPU, saves the pipeline cache, then destroys everything
/// in reverse order.
pub fn destroy(backend: *Backend) void {
    const context = backend.context;
    const device = &context.device;
    device.api().deviceWaitIdle() catch |err| log.warn(.render, "vkDeviceWaitIdle failed during shutdown: {t}", .{err});
    if (backend.storage.dir) |dir| backend.pipeline_cache.save(backend.gpa, backend.storage.io, device, dir);
    if (backend.quad_pipeline) |*pipeline| pipeline.deinit(device);
    backend.mesh_pass.deinit(context, &backend.gpu_allocator);
    backend.skinned_pass.deinit(context, &backend.gpu_allocator);
    backend.sprite_pass.deinit(backend.gpa, context, &backend.gpu_allocator);
    backend.world_pass.deinit(device);
    backend.scene_constants.deinit(context, &backend.gpu_allocator);
    backend.dynamic_lights.deinit();
    if (backend.depth) |*depth| depth.deinit(context, &backend.gpu_allocator);
    if (backend.target) |*target| target.deinit(context, &backend.gpu_allocator);
    for (&backend.vertex_buffers) |*buffer| buffer.deinit(context, &backend.gpu_allocator);
    backend.batcher.deinit();
    backend.meshes.deinit(context, &backend.gpu_allocator);
    backend.textures.deinit(context, &backend.gpu_allocator);
    backend.gpu_timers.deinit(context);
    backend.gpu_allocator.deinit();
    backend.pipeline_cache.deinit(device);
    if (backend.swapchain) |*swapchain| swapchain.deinit(backend.gpa, context);
    backend.frames.deinit(device);
    backend.window.destroyVulkanSurface(@intFromPtr(context.instance.handle), @backingInt(backend.surface));
    const gpa = backend.gpa;
    context.destroy(gpa);
    gpa.destroy(backend);
}

/// Creates a texture; see `Renderer.createTexture`.
pub fn createTexture(backend: *Backend, desc: Texture.Desc) TextureError!Texture {
    return backend.textures.create(backend.context, &backend.gpu_allocator, desc);
}

/// Replaces part of a texture; see `Renderer.updateTexture`.
pub fn updateTexture(backend: *Backend, texture: Texture, region: Texture.Region, pixels: []const u8) TextureUpdateError!void {
    return backend.textures.update(texture, region, pixels);
}

/// Frees a texture; see `Renderer.destroyTexture`.
pub fn destroyTexture(backend: *Backend, texture: Texture) void {
    backend.textures.destroy(texture, backend.frames.submitted);
}

/// Creates a mesh; see `Renderer.createMesh`.
pub fn createMesh(backend: *Backend, desc: Mesh.Desc) MeshError!Mesh {
    return backend.meshes.create(backend.context, &backend.gpu_allocator, desc);
}

/// Frees a mesh; see `Renderer.destroyMesh`.
pub fn destroyMesh(backend: *Backend, mesh: Mesh) void {
    backend.meshes.destroy(mesh, backend.frames.submitted);
}

/// Changes how content is placed and drawn; applies from the next frame.
pub fn setScaling(backend: *Backend, settings: scaling.Scaling) void {
    backend.content_scaling = settings;
}

/// Turns vsync on or off; the swapchain is rebuilt before the next frame
/// when it changes.
pub fn setVsync(backend: *Backend, vsync: bool) void {
    if (vsync == backend.vsync) return;
    backend.vsync = vsync;
    backend.stale = true;
}

/// Sets where frame times go; see `Renderer.setProfile`.
pub fn setProfile(backend: *Backend, probe: core.FrameProfile.Probe) void {
    backend.probe = probe;
}

/// Caps the dynamic lights drawn at once; see `Renderer.setDynamicLightsMax`.
pub fn setDynamicLightsMax(backend: *Backend, max: u32) void {
    backend.dynamic_lights_max = @min(max, DynamicLights.lights_max);
}

/// The size draw lists are laid out in; see `Renderer.contentSize`.
pub fn contentSize(backend: *const Backend) scaling.Size {
    return backend.content_scaling.contentSize(windowSize(backend.window));
}

/// Where the content lands in the window now, or null while the window
/// has no drawable area.
pub fn placement(backend: *const Backend) ?scaling.Placement {
    const window = windowSize(backend.window);
    if (window.width == 0 or window.height == 0) return null;
    return scaling.place(backend.content_scaling.contentSize(window), window, backend.content_scaling.mode);
}

fn windowSize(window: *const platform.Window) scaling.Size {
    return .{ .width = window.pixel_size.width, .height = window.pixel_size.height };
}

/// Draws `list` and presents it. Returns false without drawing when the
/// window has no drawable area.
pub fn drawFrame(backend: *Backend, list: *const DrawList) DrawError!bool {
    const swapchain = try backend.readySwapchain() orelse return false;
    const vkd = backend.context.device.api();
    const frame = backend.frames.current();
    const window: scaling.Size = .{ .width = swapchain.extent.width, .height = swapchain.extent.height };
    const content = backend.content_scaling.contentSize(window);
    const placed = scaling.place(content, window, backend.content_scaling.mode);
    const view: View = .{
        .window = window,
        .content = content,
        .placement = placed,
        .filter = try backend.scaledFilter(content, placed, swapchain.format),
    };
    const drawn = if (view.filter != null) backend.target.?.extent else swapchain.extent;
    try backend.readyDepth(drawn);

    const probe = backend.probe;
    const fence_wait = probe.start();
    _ = vkd.waitForFences(&.{frame.done}, .true, std.math.maxInt(u64)) catch |err| return gpuFailed("waiting for a frame", err);
    probe.stop(.draw_fence_wait, fence_wait);
    const slot: u32 = @intCast(backend.frames.index);
    backend.gpu_timers.collect(backend.context, slot, probe);
    // After the fence wait: the GPU is done with this frame's buffers.
    backend.textures.collect(backend.context, &backend.gpu_allocator, backend.frames.submitted);
    backend.meshes.collect(backend.context, &backend.gpu_allocator, backend.frames.submitted);
    const vertex_buffer = try backend.uploadVertices(list);
    const prepare = probe.start();
    const prepared: Prepared = .{
        .list = list,
        .vertex_buffer = vertex_buffer,
        .scene = try backend.prepareScene(list, content),
    };
    probe.stop(.draw_prepare_scene, prepare);
    const acquire = probe.start();
    const acquired = vkd.acquireNextImageKHR(swapchain.handle, std.math.maxInt(u64), frame.image_acquired, .null) catch |err| switch (err) {
        error.OutOfDateKHR => {
            backend.stale = true;
            return false;
        },
        else => return gpuFailed("acquiring a swapchain image", err),
    };
    probe.stop(.draw_acquire, acquire);
    if (acquired.result == .suboptimal_khr) backend.stale = true;
    // Reset only once an image is sure to be submitted, or the next wait would hang.
    vkd.resetFences(&.{frame.done}) catch |err| return gpuFailed("resetting a fence", err);

    const image = acquired.image_index;
    const record = probe.start();
    backend.recordFrame(frame, swapchain, image, prepared, view) catch |err| return gpuFailed("recording a frame", err);
    probe.stop(.draw_record, record);

    const wait = [_]vk.SemaphoreSubmitInfo{.{
        .semaphore = frame.image_acquired,
        .value = 0,
        .stage_mask = acquire_stages,
        .device_index = 0,
    }};
    const signal = [_]vk.SemaphoreSubmitInfo{.{
        .semaphore = swapchain.render_finished[image],
        .value = 0,
        // All commands, so the signal also covers the final layout change for present.
        .stage_mask = .{ .all_commands = true },
        .device_index = 0,
    }};
    const commands = [_]vk.CommandBufferSubmitInfo{.{ .command_buffer = frame.command_buffer, .device_mask = 0 }};
    const submit = probe.start();
    vkd.queueSubmit2(backend.context.device.graphics_queue, &.{.{
        .wait_semaphore_info_count = wait.len,
        .p_wait_semaphore_infos = &wait,
        .command_buffer_info_count = commands.len,
        .p_command_buffer_infos = &commands,
        .signal_semaphore_info_count = signal.len,
        .p_signal_semaphore_infos = &signal,
    }}, frame.done) catch |err| return gpuFailed("submitting a frame", err);
    probe.stop(.draw_submit, submit);
    backend.frames.advance();

    const present = probe.start();
    defer probe.stop(.draw_present, present);
    const present_result = vkd.queuePresentKHR(backend.context.device.present_queue, &.{
        .wait_semaphore_count = 1,
        .p_wait_semaphores = @ptrCast(&swapchain.render_finished[image]),
        .swapchain_count = 1,
        .p_swapchains = @ptrCast(&swapchain.handle),
        .p_image_indices = @ptrCast(&image),
    }) catch |err| switch (err) {
        error.OutOfDateKHR => {
            backend.stale = true;
            return true;
        },
        else => return gpuFailed("presenting a frame", err),
    };
    if (present_result == .suboptimal_khr) backend.stale = true;
    return true;
}

/// The stages that first touch the swapchain image: colour output when
/// drawing straight into it, transfers when the scaling pass blits into it.
const acquire_stages: vk.PipelineStageFlags2 = .{ .color_attachment_output = true, .all_transfer = true };

/// How one frame reaches the window.
const View = struct {
    window: scaling.Size,
    content: scaling.Size,
    placement: scaling.Placement,
    /// Set when the frame is drawn into `target` at the content size and
    /// blitted with this filter; null draws straight into the swapchain image.
    filter: ?vk.Filter,
};

/// The blit filter when this frame goes through the offscreen target, with
/// the target made ready; null draws straight into the swapchain image.
/// Falls back to drawing sharp (logged once) when the device cannot blit.
fn scaledFilter(backend: *Backend, content: scaling.Size, placed: scaling.Placement, format: vk.Format) DrawError!?vk.Filter {
    if (backend.content_scaling.resolution != .fixed or !placed.resamples()) {
        try backend.releaseTarget();
        return null;
    }
    const best = backend.blit_filter orelse {
        warnOnce(&backend.warned_no_blit, "this device cannot blit the window's format; drawing at the window resolution instead (logged once)");
        return null;
    };
    if (!try backend.readyTarget(.{ .width = content.width, .height = content.height }, format)) return null;
    if (backend.content_scaling.filter == .nearest) return .nearest;
    if (best == .nearest) warnOnce(&backend.warned_no_linear, "linear scaling is not supported for the window's format; using nearest (logged once)");
    return best;
}

/// Makes `target` match `extent` and `format`, rebuilding it after a GPU
/// wait (rare: only when the content size changes). Returns false (logged
/// once per size) when the target cannot be created.
fn readyTarget(backend: *Backend, extent: vk.Extent2D, format: vk.Format) DrawError!bool {
    if (backend.target) |target| {
        if (std.meta.eql(target.extent, extent) and target.format == format) return true;
    }
    if (backend.failed_target) |failed| {
        if (std.meta.eql(failed, extent)) return false;
    }
    try backend.releaseTarget();
    const max = backend.context.gpu.properties.limits.max_image_dimension_2d;
    if (extent.width > max or extent.height > max) {
        log.warn(.render, "content size {d}x{d} is over this device's limit of {d}; drawing at the window resolution instead", .{ extent.width, extent.height, max });
        backend.failed_target = extent;
        return false;
    }
    backend.target = RenderTarget.init(backend.context, &backend.gpu_allocator, extent, format) catch {
        log.warn(.render, "drawing at the window resolution instead of {d}x{d}", .{ extent.width, extent.height });
        backend.failed_target = extent;
        return false;
    };
    backend.failed_target = null;
    return true;
}

/// One frame's draw list with its data already in this frame's buffers.
const Prepared = struct {
    list: *const DrawList,
    vertex_buffer: vk.Buffer,
    /// Null when the list has no camera.
    scene: ?Scene,
};

/// The camera's view of one frame's 3D scene.
const Scene = struct {
    /// The scene constants' device address.
    constants: vk.DeviceAddress,
    /// The mesh draws' data, from `MeshPass.prepare`.
    draws: vk.DeviceAddress,
    skinned: SkinnedPass.Prepared,
    sprites: SpritePass.Prepared,
    frustum: Frustum,
};

/// Writes the scene constants and dynamic lights for `list`'s camera into
/// this frame's buffer, which the GPU must be done with; null when there is no camera.
fn prepareScene(backend: *Backend, list: *const DrawList, content: scaling.Size) DrawError!?Scene {
    const camera = list.camera orelse return null;
    const aspect = @as(f32, @floatFromInt(content.width)) / @as(f32, @floatFromInt(content.height));
    const projection: Mat4 = .perspective(camera.fov_y, aspect, camera.near);
    try backend.dynamic_lights.build(list.lights.items, camera.view, .fromPerspective(projection), backend.dynamic_lights_max);
    return .{
        .constants = try backend.scene_constants.write(backend.context, &backend.gpu_allocator, backend.frames.index, camera.view, projection, &backend.dynamic_lights, list.sceneBrightness()),
        .draws = try backend.mesh_pass.prepare(backend.context, &backend.gpu_allocator, backend.frames.index, list),
        .skinned = try backend.skinned_pass.prepare(backend.context, &backend.gpu_allocator, backend.frames.index, list),
        .sprites = try backend.sprite_pass.prepare(backend.gpa, backend.context, &backend.gpu_allocator, backend.frames.index, &backend.textures, list.sprites.items, camera.view),
        .frustum = .fromViewProjection(camera.view.mul(projection)),
    };
}

/// Makes the depth buffer match `extent`, rebuilding it after a GPU wait
/// (rare: only when the drawn size changes).
fn readyDepth(backend: *Backend, extent: vk.Extent2D) DrawError!void {
    if (backend.depth) |depth| {
        if (std.meta.eql(depth.extent, extent)) return;
    }
    if (backend.depth) |*depth| {
        backend.context.device.api().deviceWaitIdle() catch |err| return gpuFailed("waiting for the GPU before resizing the depth buffer", err);
        depth.deinit(backend.context, &backend.gpu_allocator);
        backend.depth = null;
    }
    backend.depth = try DepthBuffer.init(backend.context, &backend.gpu_allocator, extent);
}

/// Frees the offscreen target, if any, once the GPU is done with it.
fn releaseTarget(backend: *Backend) DrawError!void {
    var target = backend.target orelse return;
    backend.context.device.api().deviceWaitIdle() catch |err| return gpuFailed("waiting for the GPU before freeing the render target", err);
    target.deinit(backend.context, &backend.gpu_allocator);
    backend.target = null;
}

fn warnOnce(warned: *bool, comptime message: []const u8) void {
    if (warned.*) return;
    log.warn(.render, message, .{});
    warned.* = true;
}

/// The swapchain to draw with, rebuilt first if the window size changed or
/// it went stale; null while the window has no drawable area.
fn readySwapchain(backend: *Backend) DrawError!?*Swapchain {
    const size = backend.window.pixel_size;
    if (size.width == 0 or size.height == 0) return null;
    if (backend.swapchain) |*swapchain| {
        const resized = swapchain.extent.width != size.width or swapchain.extent.height != size.height;
        if (!resized and !backend.stale) return swapchain;
    }
    try backend.rebuildSwapchain(.{ .width = size.width, .height = size.height });
    return &backend.swapchain.?;
}

fn rebuildSwapchain(backend: *Backend, extent: vk.Extent2D) DrawError!void {
    const context = backend.context;
    // Simple and safe: resizes and vsync changes are rare, so a full GPU wait costs nothing that matters.
    context.device.api().deviceWaitIdle() catch |err| return gpuFailed("waiting for the GPU before a resize", err);
    const old = if (backend.swapchain) |*swapchain| swapchain.handle else .null;
    const fresh = try Swapchain.init(backend.gpa, context, backend.surface, extent, old, backend.vsync);
    if (backend.swapchain) |*swapchain| swapchain.deinit(backend.gpa, context);
    backend.swapchain = fresh;
    backend.stale = false;
    backend.blit_filter = if (fresh.transfer_dst) RenderTarget.blitFilter(context, fresh.format) else null;
    try backend.matchPipelines(fresh.format);
    try backend.mesh_pass.matchFormat(&context.device, backend.pipeline_cache.handle, fresh.format, backend.textures.set_layout);
    try backend.skinned_pass.matchFormat(&context.device, backend.pipeline_cache.handle, fresh.format, backend.textures.set_layout);
    try backend.sprite_pass.matchFormat(&context.device, backend.pipeline_cache.handle, fresh.format, backend.textures.set_layout);
    try backend.world_pass.matchFormat(&context.device, backend.pipeline_cache.handle, fresh.format, backend.textures.set_layout);
}

/// (Re)builds the pipelines when there are none yet or the swapchain format changed.
fn matchPipelines(backend: *Backend, format: vk.Format) Pipeline.Error!void {
    if (backend.quad_pipeline) |pipeline| {
        if (pipeline.color_format == format) return;
    }
    const device = &backend.context.device;
    const io = backend.storage.io;
    const start = std.Io.Timestamp.now(io, .awake);
    const fresh = try Pipeline.init(device, backend.pipeline_cache.handle, .{
        .spirv = &shaders.quad,
        .vertex_entry = "vertexMain",
        .fragment_entry = "fragmentMain",
        .color_format = format,
        .depth_format = DepthBuffer.format,
        .vertex_attributes = &instance_attributes,
        .vertex_stride = @sizeOf(Batcher2d.Instance),
        .instanced = true,
        .push_constant_size = @sizeOf(QuadConstants),
        .set_layouts = &.{backend.textures.set_layout},
        .blend = .alpha,
        .name = "quad",
    });
    if (backend.quad_pipeline) |*old| old.deinit(device);
    backend.quad_pipeline = fresh;
    log.debug(.render, "quad pipeline built in {d} us", .{start.untilNow(io, .awake).toMicroseconds()});
}

/// The quad pipeline's push constants; must match `QuadConstants` in `shaders/quad.slang`.
const QuadConstants = extern struct {
    /// Content pixels to clip space; uploaded as-is, see the shader's header.
    projection: Mat4,
};

/// `Batcher2d.Instance` as the quad shader reads it.
const instance_attributes = [_]vk.VertexInputAttributeDescription{
    .{ .location = 0, .binding = 0, .format = .r32g32_sfloat, .offset = @offsetOf(Batcher2d.Instance, "position") },
    .{ .location = 1, .binding = 0, .format = .r32g32_sfloat, .offset = @offsetOf(Batcher2d.Instance, "size") },
    .{ .location = 2, .binding = 0, .format = .r32g32_sfloat, .offset = @offsetOf(Batcher2d.Instance, "uv_position") },
    .{ .location = 3, .binding = 0, .format = .r32g32_sfloat, .offset = @offsetOf(Batcher2d.Instance, "uv_size") },
    .{ .location = 4, .binding = 0, .format = .r32g32b32a32_sfloat, .offset = @offsetOf(Batcher2d.Instance, "color") },
    .{ .location = 5, .binding = 0, .format = .r32_uint, .offset = @offsetOf(Batcher2d.Instance, "texture") },
    .{ .location = 6, .binding = 0, .format = .r32_sfloat, .offset = @offsetOf(Batcher2d.Instance, "corner_power") },
    .{ .location = 7, .binding = 0, .format = .r32g32b32a32_sfloat, .offset = @offsetOf(Batcher2d.Instance, "corner_radius") },
    .{ .location = 8, .binding = 0, .format = .r32g32b32a32_sfloat, .offset = @offsetOf(Batcher2d.Instance, "border") },
};

/// Batches `list` and copies its instances into the current frame's
/// buffer, which the GPU must be done with. Returns that buffer.
fn uploadVertices(backend: *Backend, list: *const DrawList) DrawError!vk.Buffer {
    const probe = backend.probe;
    const batch = probe.start();
    try backend.batcher.build(list, backend);
    probe.stop(.draw_batch, batch);
    const upload = probe.start();
    defer probe.stop(.draw_upload, upload);
    const bytes = std.mem.sliceAsBytes(backend.batcher.instances.items);
    const buffer = &backend.vertex_buffers[backend.frames.index];
    const mapped = try buffer.reserve(backend.context, &backend.gpu_allocator, bytes.len);
    @memcpy(mapped[0..bytes.len], bytes);
    return buffer.handle;
}

fn recordFrame(backend: *Backend, frame: *const FrameSync.Frame, swapchain: *const Swapchain, image: u32, prepared: Prepared, view: View) !void {
    const vkd = backend.context.device.api();
    const command_buffer = frame.command_buffer;
    try vkd.resetCommandPool(frame.command_pool, .{});
    try vkd.beginCommandBuffer(command_buffer, &.{ .flags = .{ .one_time_submit = true } });
    backend.gpu_timers.begin(vkd, command_buffer, @intCast(backend.frames.index), backend.probe.enabled());
    const upload = backend.probe.start();
    try backend.textures.record(backend.context, &backend.gpu_allocator, command_buffer, backend.frames.index);
    try backend.meshes.record(backend.context, &backend.gpu_allocator, command_buffer, backend.frames.index);
    backend.probe.stop(.draw_upload, upload);
    backend.gpu_timers.mark(vkd, command_buffer, .upload);
    backend.prepareDepth(command_buffer);
    if (view.filter) |filter| {
        backend.recordScaled(command_buffer, swapchain.images[image], prepared, view, filter);
    } else {
        backend.recordDirect(command_buffer, swapchain, image, prepared, view);
    }
    backend.gpu_timers.mark(vkd, command_buffer, .blit);
    try vkd.endCommandBuffer(command_buffer);
}

/// Readies the depth buffer to be cleared and tested, after the previous
/// frame's depth tests on it.
fn prepareDepth(backend: *Backend, command_buffer: vk.CommandBuffer) void {
    const fragment_tests: vk.PipelineStageFlags2 = .{ .early_fragment_tests = true, .late_fragment_tests = true };
    barrier.transition(backend.context.device.api(), command_buffer, backend.depth.?.image, .{
        .src_stage_mask = fragment_tests,
        .src_access_mask = .{ .depth_stencil_attachment_write = true },
        .dst_stage_mask = fragment_tests,
        .dst_access_mask = .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true },
        .old_layout = .undefined,
        .new_layout = .depth_attachment_optimal,
        .aspect = .{ .depth = true },
    });
}

/// Draws straight into the swapchain image, with the content's projection
/// spread over the placed rectangle; bars are a black clear around it.
fn recordDirect(backend: *Backend, command_buffer: vk.CommandBuffer, swapchain: *const Swapchain, image: u32, prepared: Prepared, view: View) void {
    const vkd = backend.context.device.api();
    const clear_color = prepared.list.dimmedClearColor();
    const bars = view.placement.hasBars(view.window);
    barrier.transition(vkd, command_buffer, swapchain.images[image], .{
        .src_stage_mask = acquire_stages,
        .dst_stage_mask = .{ .color_attachment_output = true },
        .dst_access_mask = .{ .color_attachment_write = true },
        .old_layout = .undefined,
        .new_layout = .color_attachment_optimal,
    });
    backend.beginRendering(command_buffer, swapchain.views[image], swapchain.extent, if (bars) bar_color else clear_color);
    if (bars) {
        vkd.cmdClearAttachments(command_buffer, &.{.{
            .aspect_mask = .{ .color = true },
            .color_attachment = 0,
            .clear_value = .{ .color = .{ .float_32 = clear_color } },
        }}, &.{.{ .rect = rect2d(view.placement.dst), .base_array_layer = 0, .layer_count = 1 }});
    }
    backend.recordScene(command_buffer, prepared, view.placement, view.content);
    backend.recordQuads(command_buffer, view.placement, prepared.vertex_buffer);
    vkd.cmdEndRendering(command_buffer);
    barrier.transition(vkd, command_buffer, swapchain.images[image], .{
        .src_stage_mask = .{ .color_attachment_output = true },
        .src_access_mask = .{ .color_attachment_write = true },
        .old_layout = .color_attachment_optimal,
        .new_layout = .present_src_khr,
    });
}

/// Draws into the offscreen target at the content size, then blits the
/// placed part of it into the swapchain image over a black clear.
fn recordScaled(backend: *Backend, command_buffer: vk.CommandBuffer, swapchain_image: vk.Image, prepared: Prepared, view: View, filter: vk.Filter) void {
    const vkd = backend.context.device.api();
    const clear_color = prepared.list.dimmedClearColor();
    const target = &backend.target.?;
    const content: scaling.Size = .{ .width = target.extent.width, .height = target.extent.height };
    // The previous frame's blit may still be reading the target.
    barrier.transition(vkd, command_buffer, target.image, .{
        .src_stage_mask = .{ .all_transfer = true },
        .dst_stage_mask = .{ .color_attachment_output = true },
        .dst_access_mask = .{ .color_attachment_write = true },
        .old_layout = .undefined,
        .new_layout = .color_attachment_optimal,
    });
    backend.beginRendering(command_buffer, target.view, target.extent, clear_color);
    const whole: scaling.Placement = .{ .src = .full(content), .dst = .full(content) };
    backend.recordScene(command_buffer, prepared, whole, content);
    backend.recordQuads(command_buffer, whole, prepared.vertex_buffer);
    vkd.cmdEndRendering(command_buffer);
    barrier.transition(vkd, command_buffer, target.image, .{
        .src_stage_mask = .{ .color_attachment_output = true },
        .src_access_mask = .{ .color_attachment_write = true },
        .dst_stage_mask = .{ .blit = true },
        .dst_access_mask = .{ .transfer_read = true },
        .old_layout = .color_attachment_optimal,
        .new_layout = .transfer_src_optimal,
    });
    barrier.transition(vkd, command_buffer, swapchain_image, .{
        .src_stage_mask = acquire_stages,
        .dst_stage_mask = .{ .clear = true, .blit = true },
        .dst_access_mask = .{ .transfer_write = true },
        .old_layout = .undefined,
        .new_layout = .transfer_dst_optimal,
    });
    if (view.placement.hasBars(view.window)) {
        vkd.cmdClearColorImage(command_buffer, swapchain_image, .transfer_dst_optimal, &.{ .float_32 = bar_color }, &.{Swapchain.color_range});
        barrier.transition(vkd, command_buffer, swapchain_image, .{
            .src_stage_mask = .{ .clear = true },
            .src_access_mask = .{ .transfer_write = true },
            .dst_stage_mask = .{ .blit = true },
            .dst_access_mask = .{ .transfer_write = true },
            .old_layout = .transfer_dst_optimal,
            .new_layout = .transfer_dst_optimal,
        });
    }
    const layers: vk.ImageSubresourceLayers = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 };
    const regions = [_]vk.ImageBlit2{.{
        .src_subresource = layers,
        .src_offsets = corners(view.placement.src),
        .dst_subresource = layers,
        .dst_offsets = corners(view.placement.dst),
    }};
    vkd.cmdBlitImage2(command_buffer, &.{
        .src_image = target.image,
        .src_image_layout = .transfer_src_optimal,
        .dst_image = swapchain_image,
        .dst_image_layout = .transfer_dst_optimal,
        .region_count = regions.len,
        .p_regions = &regions,
        .filter = filter,
    });
    barrier.transition(vkd, command_buffer, swapchain_image, .{
        .src_stage_mask = .{ .blit = true },
        .src_access_mask = .{ .transfer_write = true },
        .old_layout = .transfer_dst_optimal,
        .new_layout = .present_src_khr,
    });
}

/// The colour around the placed content.
const bar_color: DrawList.Color = .{ 0, 0, 0, 1 };

/// Begins rendering into `view` cleared to `clear_color`, with the depth
/// buffer (which must match `extent`) cleared to the farthest depth.
fn beginRendering(backend: *Backend, command_buffer: vk.CommandBuffer, view: vk.ImageView, extent: vk.Extent2D, clear_color: DrawList.Color) void {
    const depth: vk.RenderingAttachmentInfo = .{
        .image_view = backend.depth.?.view,
        .image_layout = .depth_attachment_optimal,
        .resolve_mode = .{},
        .resolve_image_layout = .undefined,
        .load_op = .clear,
        .store_op = .dont_care,
        .clear_value = .{ .depth_stencil = .{ .depth = DepthBuffer.clear_depth, .stencil = 0 } },
    };
    const attachments = [_]vk.RenderingAttachmentInfo{.{
        .image_view = view,
        .image_layout = .color_attachment_optimal,
        .resolve_mode = .{},
        .resolve_image_layout = .undefined,
        .load_op = .clear,
        .store_op = .store,
        .clear_value = .{ .color = .{ .float_32 = clear_color } },
    }};
    backend.context.device.api().cmdBeginRendering(command_buffer, &.{
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = extent },
        .layer_count = 1,
        .view_mask = 0,
        .color_attachment_count = attachments.len,
        .p_color_attachments = &attachments,
        .p_depth_attachment = &depth,
    });
}

/// Records the draw list's 3D scene, if it has a camera, with the whole
/// `content` laid out as `placed` lays out its `src` part, clipped to `placed.dst`.
fn recordScene(backend: *Backend, command_buffer: vk.CommandBuffer, prepared: Prepared, placed: scaling.Placement, content: scaling.Size) void {
    const scene = prepared.scene orelse {
        backend.gpu_timers.mark(backend.context.device.api(), command_buffer, .sprites);
        return;
    };
    const src = placed.src;
    const dst = placed.dst;
    const scale_x = @as(f32, @floatFromInt(dst.width)) / @as(f32, @floatFromInt(src.width));
    const scale_y = @as(f32, @floatFromInt(dst.height)) / @as(f32, @floatFromInt(src.height));
    const x = @as(f32, @floatFromInt(dst.x)) - @as(f32, @floatFromInt(src.x)) * scale_x;
    const y = @as(f32, @floatFromInt(dst.y)) - @as(f32, @floatFromInt(src.y)) * scale_y;
    const height = @as(f32, @floatFromInt(content.height)) * scale_y;
    // Flipped like `Pipeline.flippedViewport`, so clip space keeps +Y up.
    const viewport: vk.Viewport = .{
        .x = x,
        .y = y + height,
        .width = @as(f32, @floatFromInt(content.width)) * scale_x,
        .height = -height,
        .min_depth = 0,
        .max_depth = 1,
    };
    const scene_viewport = DepthBuffer.layerViewport(viewport, .scene);
    const vkd = backend.context.device.api();
    const timers = &backend.gpu_timers;
    if (prepared.list.world) |world| {
        backend.world_pass.record(vkd, command_buffer, &backend.meshes, &backend.textures, world, scene.constants, scene.frustum, scene_viewport, rect2d(dst));
    }
    timers.mark(vkd, command_buffer, .world);
    backend.mesh_pass.record(vkd, command_buffer, &backend.meshes, &backend.textures, prepared.list, scene.draws, scene.constants, viewport, rect2d(dst));
    timers.mark(vkd, command_buffer, .mesh);
    backend.skinned_pass.record(vkd, command_buffer, &backend.meshes, &backend.textures, prepared.list, scene.skinned, scene.constants, viewport, rect2d(dst));
    timers.mark(vkd, command_buffer, .skinned);
    backend.sprite_pass.record(vkd, command_buffer, &backend.textures, scene.sprites, scene.constants, scene_viewport, rect2d(dst));
    timers.mark(vkd, command_buffer, .sprites);
}

/// Records the batched quads with `placed.src` (content pixels) spread over
/// `placed.dst` (pixels of the image being drawn).
fn recordQuads(backend: *Backend, command_buffer: vk.CommandBuffer, placed: scaling.Placement, vertex_buffer: vk.Buffer) void {
    const vkd = backend.context.device.api();
    const pipeline = backend.quad_pipeline.?;
    vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline.layout, 0, &.{backend.textures.set}, null);
    vkd.cmdSetViewport(command_buffer, 0, &.{Pipeline.flippedViewport(rect2d(placed.dst))});
    vkd.cmdBindVertexBuffers(command_buffer, 0, &.{vertex_buffer}, &.{0});
    const src = placed.src;
    const left: f32 = @floatFromInt(src.x);
    const top: f32 = @floatFromInt(src.y);
    const right = left + @as(f32, @floatFromInt(src.width));
    const bottom = top + @as(f32, @floatFromInt(src.height));
    const constants: QuadConstants = .{ .projection = .orthographic(left, right, top, bottom, 0, 1) };
    vkd.cmdPushConstants(command_buffer, pipeline.layout, .{ .vertex = true }, 0, @sizeOf(QuadConstants), &constants);
    for (backend.batcher.batches.items) |batch| {
        vkd.cmdSetScissor(command_buffer, 0, &.{rect2d(placed.scissor(batch.clip))});
        vkd.cmdDraw(command_buffer, Batcher2d.vertices_per_quad, batch.instance_count, 0, batch.first_instance);
    }
    backend.gpu_timers.mark(vkd, command_buffer, .quads);
}

fn rect2d(rect: scaling.Rect) vk.Rect2D {
    return .{
        .offset = .{ .x = @intCast(rect.x), .y = @intCast(rect.y) },
        .extent = .{ .width = rect.width, .height = rect.height },
    };
}

/// A blit region's two corners.
fn corners(rect: scaling.Rect) [2]vk.Offset3D {
    return .{
        .{ .x = @intCast(rect.x), .y = @intCast(rect.y), .z = 0 },
        .{ .x = @intCast(rect.x + rect.width), .y = @intCast(rect.y + rect.height), .z = 1 },
    };
}

/// The descriptor slot for `texture` (`Batcher2d.build` calls it), falling back to white (logged once)
/// for a texture that was destroyed while a draw list still held it.
pub fn textureIndex(backend: *Backend, texture: ?Texture) u32 {
    return backend.textures.descriptorIndex(texture) orelse {
        if (!backend.warned_stale_texture) {
            log.warn(.render, "a draw list used destroyed texture {f}; drawing it white (logged once)", .{texture.?.handle});
            backend.warned_stale_texture = true;
        }
        return backend.textures.descriptorIndex(null).?;
    };
}

fn gpuFailed(what: []const u8, err: anyerror) DrawError {
    log.err(.render, "{s} failed: {t}", .{ what, err });
    return error.GpuFailed;
}
