//! The Vulkan backend for one window: device context, surface, swapchain,
//! GPU memory, textures, meshes, and frames in flight. What is drawn in a
//! frame is `FrameRecorder`'s.
//! Rebuilds the swapchain when the window resizes or the driver reports it
//! stale, and skips drawing while minimised. Content is drawn straight into
//! the swapchain image, or, for `fixed` resolution, into an image that is
//! scaled into it.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Swapchain = @import("Swapchain.zig");
const VulkanHost = @import("../VulkanHost.zig");
const FrameSync = @import("FrameSync.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const GpuTimers = @import("GpuTimers.zig");
const PipelineCache = @import("PipelineCache.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const FrameRecorder = @import("FrameRecorder.zig");
const GlassPass = @import("GlassPass.zig");
const TransparentPass = @import("TransparentPass.zig");
const GlassDetail = @import("../GlassDetail.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Shaders = @import("Shaders.zig");
const Textures = @import("Textures.zig");
const Meshes = @import("Meshes.zig");
const LayerTables = @import("LayerTables.zig");
const ParticleCollisions = @import("ParticleCollisions.zig");
const GroundFogSim = @import("GroundFogSim.zig");
const ParticlePool = @import("ParticlePool.zig");
const DynamicLights = @import("../DynamicLights.zig");
const Frame = @import("../Frame.zig");
const Shader = @import("../Shader.zig");
const Texture = @import("../Texture.zig");
const Sky = @import("../Sky.zig");
const SubsurfaceScattering = @import("../SubsurfaceScattering.zig");
const LightShadows = @import("../LightShadows.zig");
const SunShadows = @import("../SunShadows.zig");
const TracedReflections = @import("../TracedReflections.zig");
const Mesh = @import("../Mesh.zig");
const ParticleBurst = @import("../ParticleBurst.zig");
const ParticleCounts = @import("../ParticleCounts.zig");
const ParticleShape = @import("../ParticleShape.zig");
const GroundFog = @import("../GroundFog.zig");
const gpu_fault = @import("gpu_fault.zig");
const LooseGround = @import("../LooseGround.zig");
const LooseGroundSkin = @import("../LooseGroundSkin.zig");
const GroundFogQuality = @import("../GroundFogQuality.zig");
const Overlay = @import("../Overlay.zig");
const ParticleWorld = @import("../ParticleWorld.zig");
const Weather = @import("../Weather.zig");
const frame_plan = @import("../frame_plan.zig");
const WarmUpProgress = @import("../WarmUpProgress.zig");
const scaling = @import("../scaling.zig");

const log = core.log;

/// Heap-allocated (it holds the context's pointer-stable dispatch tables);
/// create with `create`, free with `destroy` before the window and Vulkan
/// library go. Main thread only.
pub const Backend = @This();

/// Startup failures; the reason is logged before returning.
pub const Error = Context.Error || Swapchain.Error || FrameSync.Error || PipelineCache.Error || Textures.Error || Meshes.Error || LayerTables.Error || platform.Window.Error;

/// Texture creation failures; the reason is logged before returning.
pub const TextureError = Textures.Error;

/// Texture update failures; the reason is logged before returning.
pub const TextureUpdateError = Textures.UpdateError;

/// Mesh creation failures; the reason is logged before returning.
pub const MeshError = Meshes.Error;

/// Failures of `setGroundFogs`, logged before returning.
pub const GroundFogError = GroundFogSim.SetError;
/// See `Renderer.LooseGroundError`.
pub const LooseGroundError = LooseGround.Error || LooseGroundSkin.Error || GpuBuffer.Error || std.mem.Allocator.Error;

/// Failures of `setParticleWorld`, logged before returning.
pub const ParticleWorldError = ParticleCollisions.Error;

/// Shader creation failures; the reason is logged before returning.
pub const ShaderError = Shaders.Error || Textures.Error;

/// Drawing failures that end rendering (device lost, out of memory, ...);
/// the reason is logged before returning.
pub const DrawError = error{GpuFailed} || std.mem.Allocator.Error || Swapchain.Error || FrameRecorder.Error;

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
warm_up: PipelineWarmUp,
gpu_allocator: GpuAllocator,
textures: Textures,
meshes: Meshes,
layer_tables: LayerTables,
recorder: FrameRecorder,
/// Set when present or acquire reports the swapchain no longer matches,
/// or when `vsync` changes.
stale: bool = false,
/// Whether presenting waits for the display; see `Swapchain.choosePresentMode`.
vsync: bool = true,
/// Whether the last frame was shown elsewhere too (`Frame.show`), which then
/// sets the pace, so that presenting must not wait for the display.
paced_elsewhere: bool = false,
/// How content is placed in the window and drawn; see `scaling.Scaling`.
content_scaling: scaling.Scaling = .{},
/// A content size too large for the device, so it is logged once.
refused_size: ?scaling.Size = null,
/// The best filter for scaling into the swapchain; null when it cannot be done.
blit_filter: ?vk.Filter = null,
warned_no_blit: bool = false,
warned_no_linear: bool = false,
/// Where the frame's time is reported; see `Renderer.setProfile`.
probe: core.FrameProfile.Probe = .{},
gpu_timers: GpuTimers,

/// Brings up Vulkan for `window`. `library`, `window`, and `storage.dir`
/// must outlive the backend; `gpa` owns it and its swapchain arrays. See
/// `Renderer.createOn` for `host`.
pub fn create(gpa: std.mem.Allocator, storage: Storage, library: *const platform.VulkanLibrary, window: *platform.Window, host: ?VulkanHost) Error!*Backend {
    const context = try Context.create(gpa, library, window.title, host);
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
        .warm_up = .{ .gpa = gpa, .io = storage.io, .device = &context.device, .cache = pipeline_cache.handle },
        .gpu_allocator = .init(gpa, context),
        .textures = undefined,
        .meshes = undefined,
        .layer_tables = undefined,
        .recorder = undefined,
        .gpu_timers = .init(gpa, context),
    };
    errdefer backend.gpu_timers.deinit(context);
    errdefer backend.gpu_allocator.deinit();
    backend.textures = try .init(gpa, context, &backend.gpu_allocator);
    errdefer backend.textures.deinit(context, &backend.gpu_allocator);
    backend.meshes = try .init(gpa);
    errdefer backend.meshes.deinit(context, &backend.gpu_allocator);
    backend.layer_tables = try .create(gpa, context, &backend.gpu_allocator, &backend.meshes.uploads);
    errdefer backend.layer_tables.destroy(context, &backend.gpu_allocator);
    backend.recorder = try .init(.{
        .gpa = gpa,
        .context = context,
        .allocator = &backend.gpu_allocator,
        .textures = &backend.textures,
        .meshes = &backend.meshes,
        .layer_tables = backend.layer_tables.addresses,
        .pipeline_cache = backend.pipeline_cache.handle,
        .warm_up = &backend.warm_up,
    });
    return backend;
}

/// Waits for the GPU, saves the pipeline cache, then destroys everything
/// in reverse order.
pub fn destroy(backend: *Backend) void {
    const context = backend.context;
    const device = &context.device;
    device.api().deviceWaitIdle() catch |err| log.warn(.render, "vkDeviceWaitIdle failed during shutdown: {t}", .{err});
    backend.warm_up.deinit();
    if (backend.storage.dir) |dir| backend.pipeline_cache.save(backend.gpa, backend.storage.io, device, dir);
    backend.recorder.deinit();
    backend.layer_tables.destroy(context, &backend.gpu_allocator);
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

/// See `Renderer.vulkanHandles`.
pub fn handles(backend: *const Backend) VulkanHost.Handles {
    const context = backend.context;
    return .{
        .instance = @intFromPtr(context.instance.handle),
        .gpu = @intFromPtr(context.gpu.handle),
        .device = @intFromPtr(context.device.handle),
        .queue_family = context.gpu.queues.graphics,
    };
}

/// See `Renderer.waitIdle`.
pub fn waitIdle(backend: *Backend) DrawError!void {
    backend.context.device.api().deviceWaitIdle() catch |err| return backend.frameFailed("waiting for the GPU", err);
}

/// Creates a texture; see `Renderer.createTexture`.
pub fn createTexture(backend: *Backend, desc: Texture.Desc) TextureError!Texture {
    return backend.textures.create(backend.context, &backend.gpu_allocator, desc);
}

/// Creates a cubemap; see `Renderer.createCubemap`.
pub fn createCubemap(backend: *Backend, desc: Texture.CubeDesc) TextureError!Texture {
    return backend.textures.createCube(backend.context, &backend.gpu_allocator, desc);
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

/// Creates a shader; see `Renderer.createShader`.
pub fn createShader(backend: *Backend, desc: Shader.Desc) ShaderError!Shader {
    if (desc.kind == .surface) try backend.textures.createNoise(backend.gpa, backend.context, &backend.gpu_allocator);
    return backend.recorder.createShader(desc);
}

/// Frees a shader; see `Renderer.destroyShader`.
pub fn destroyShader(backend: *Backend, shader: Shader) void {
    backend.recorder.shaders.destroy(shader, backend.frames.submitted, &backend.warm_up);
}

/// Replaces the overlays; see `Renderer.setOverlays`.
pub fn setOverlays(backend: *Backend, overlays: ?Overlay.Shaders) ShaderError!void {
    if (overlays != null) try backend.textures.createNoise(backend.gpa, backend.context, &backend.gpu_allocator);
    return backend.recorder.setOverlays(overlays, backend.frames.submitted, &backend.warm_up);
}

/// Compiles what `frame` draws with in the background; see `Renderer.warmUp`.
pub fn warmUp(backend: *Backend, frame: *const Frame) DrawError!void {
    const swapchain = try backend.readySwapchain() orelse return;
    try backend.recorder.warmUp(frame, backend.viewFor(swapchain), swapchain.format, &backend.warm_up);
    backend.warm_up.start();
}

/// How far it has come; see `Renderer.warmUpProgress`.
pub fn warmUpProgress(backend: *Backend) WarmUpProgress {
    return backend.warm_up.progress();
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
    backend.recorder.scenes.dynamic_lights_max = @min(max, DynamicLights.lights_max);
}

/// Caps the transparent layers peeled; see `Renderer.setTransparentLayersMax`.
pub fn setTransparentLayersMax(backend: *Backend, max: u32) void {
    backend.recorder.scenes.transparent_pass.layers_max = @min(max, TransparentPass.layers_limit);
}

/// Sets whether glass bends what is behind it; see `Renderer.setGlassRefraction`.
pub fn setGlassRefraction(backend: *Backend, on: bool) void {
    backend.recorder.scenes.transparent_pass.refraction = on;
}

/// Sets what glass gives up with distance; see `Renderer.setGlassDetail`.
pub fn setGlassDetail(backend: *Backend, detail: GlassDetail) void {
    backend.recorder.scenes.transparent_pass.detail = detail;
}

/// Sets the sky drawn behind scenes; see `Renderer.setSky`.
pub fn setSky(backend: *Backend, sky: ?Sky) void {
    backend.recorder.setSky(sky);
}

/// Sets how suns' shadows are drawn; see `Renderer.setSunShadows`.
pub fn setSunShadows(backend: *Backend, shadows: SunShadows) void {
    backend.recorder.sun_shadows.settings = shadows.clamped();
}

/// Sets how dynamic lights' shadows are drawn; see `Renderer.setLightShadows`.
pub fn setLightShadows(backend: *Backend, shadows: LightShadows) void {
    backend.recorder.light_shadows.settings = shadows.clamped();
}

/// Whether suns cast shadows in the last frame drawn; see `Renderer.drawsSunShadows`.
pub fn drawsSunShadows(backend: *const Backend) bool {
    return backend.recorder.draws_sun_shadows;
}

/// Sets how shiny surfaces mirror moving things; see `Renderer.setTracedReflections`.
pub fn setTracedReflections(backend: *Backend, reflections: TracedReflections) void {
    backend.recorder.traced_reflections = reflections.clamped();
}

/// Sets whether rays find what is seen through glass; see `Renderer.setTracedGlass`.
pub fn setTracedGlass(backend: *Backend, on: bool) void {
    backend.recorder.traced_glass = on;
}

/// Whether the world's blocker is wanted; see `Renderer.readsBlocker`.
pub fn readsBlocker(backend: *const Backend) bool {
    return backend.recorder.readsBlocker();
}

/// Plays particles; see `Renderer.playParticles`.
pub fn playParticles(backend: *Backend, burst: ParticleBurst) std.mem.Allocator.Error!void {
    return backend.recorder.particles.play(burst);
}

/// See `Renderer.setParticleLight`.
pub fn setParticleLight(backend: *Backend, baked: ?[3]f32) void {
    backend.recorder.particles.setLight(baked);
}

/// Has weather go on; see `Renderer.setWeather`.
pub fn setWeather(backend: *Backend, weather: Weather) std.mem.Allocator.Error!void {
    return backend.recorder.particles.setWeather(weather);
}

/// Moves the particles; see `Renderer.stepParticles`.
pub fn stepParticles(backend: *Backend, seconds: f32) void {
    backend.recorder.particles.bursts.step(seconds);
}

/// Removes the particles; see `Renderer.clearParticles`.
pub fn clearParticles(backend: *Backend) void {
    backend.recorder.particles.clear();
}

/// Caps the particles alive; see `Renderer.setParticlesMax`.
pub fn setParticlesMax(backend: *Backend, max: u32) void {
    backend.recorder.particles.alive_max = @min(max, ParticlePool.particles_limit);
}

/// Sets the meshes particles collide with; see `Renderer.setParticleWorld`.
pub fn setParticleWorld(backend: *Backend, world: *const ParticleWorld) ParticleWorldError!void {
    return backend.recorder.particles.collisions.setWorld(backend.context, &backend.gpu_allocator, &backend.meshes.uploads, world, backend.frames.submitted);
}

/// Sets the moving shapes particles collide with; see `Renderer.setParticleShapes`.
pub fn setParticleShapes(backend: *Backend, shapes: []const ParticleShape) void {
    backend.recorder.particles.collisions.shapes.set(shapes);
}

/// Replaces the ground fogs; see `Renderer.setGroundFogs`.
pub fn setGroundFogs(backend: *Backend, fogs: []const GroundFog.Desc) GroundFogError!void {
    return backend.recorder.ground_fog.set(backend.context, &backend.gpu_allocator, &backend.meshes.uploads, fogs, backend.frames.submitted);
}

/// Moves the ground fogs on; see `Renderer.stepGroundFog`.
pub fn stepGroundFog(backend: *Backend, seconds: f32, stirrers: []const GroundFog.Stirrer) void {
    backend.recorder.ground_fog.step(seconds, stirrers);
}

/// Replaces the loose ground; see `Renderer.setLooseGround`.
pub fn setLooseGround(backend: *Backend, ground: ?LooseGround) LooseGroundError!void {
    if (ground != null) try backend.recorder.scenes.loose_ground_pass.ready(backend.context, &backend.gpu_allocator, &backend.meshes.uploads);
    return backend.recorder.loose_ground.set(ground, backend.frames.submitted);
}

/// Gives it meshes for its sheets; see `Renderer.setLooseGroundSkin`.
pub fn setLooseGroundSkin(backend: *Backend, skin: ?*const LooseGroundSkin) LooseGroundError!void {
    return backend.recorder.loose_ground.setSkin(backend.context, &backend.gpu_allocator, &backend.meshes.uploads, skin, backend.frames.submitted);
}

/// Says how much of it each spot gets; see `Renderer.setLooseGroundShares`.
pub fn setLooseGroundShares(backend: *Backend, shares: []const u8) void {
    backend.recorder.loose_ground.setShares(shares);
}

/// Makes cells near the camera finer or coarser; see `Renderer.setLooseGroundFineness`.
pub fn setLooseGroundFineness(backend: *Backend, parts: u32) void {
    backend.recorder.loose_ground.setFineness(parts);
}

/// Sets what may press into it; see `Renderer.setLooseGroundShapes`.
pub fn setLooseGroundShapes(backend: *Backend, shapes: []const LooseGround.Shape) LooseGroundError!void {
    return backend.recorder.loose_ground.setShapes(backend.context, &backend.gpu_allocator, &backend.meshes.uploads, shapes);
}

/// Sets what is in the way of what presses into it; see `Renderer.setLooseGroundSpreads`.
pub fn setLooseGroundSpreads(backend: *Backend, image: ?Texture) void {
    backend.recorder.loose_ground.spreads = image;
}

/// Presses into it; see `Renderer.pressLooseGround`.
pub fn pressLooseGround(backend: *Backend, place: u32, press: LooseGround.Press) std.mem.Allocator.Error!void {
    return backend.recorder.loose_ground.press(place, press);
}

/// See `Renderer.pressLooseGroundNow`.
pub fn pressLooseGroundNow(backend: *Backend, press: LooseGround.Press) std.mem.Allocator.Error!void {
    return backend.recorder.loose_ground.pressNow(press);
}

/// Takes back what was pressed; see `Renderer.smoothLooseGround`.
pub fn smoothLooseGround(backend: *Backend) void {
    backend.recorder.loose_ground.smooth();
}

/// Moves it on; see `Renderer.stepLooseGround`.
pub fn stepLooseGround(backend: *Backend, seconds: f32, state: LooseGround.State) void {
    backend.recorder.loose_ground.step(seconds, state, backend.frames.submitted);
}

/// Sets how ground fog is drawn; see `Renderer.setGroundFogQuality`.
pub fn setGroundFogQuality(backend: *Backend, quality: GroundFogQuality) void {
    backend.recorder.scenes.ground_fog_pass.quality = quality.clamped();
}

/// How many particles there are; see `Renderer.particleCounts`.
pub fn particleCounts(backend: *const Backend) ParticleCounts {
    return backend.recorder.particles.counts;
}

/// Sets the wavelengths dispersive glass is followed at; see `Renderer.setGlassSpectrumSamples`.
pub fn setGlassSpectrumSamples(backend: *Backend, count: u32) void {
    backend.recorder.glass.spectrum_samples = std.math.clamp(count, 1, GlassPass.spectrum_samples_max);
}

/// See `Renderer.setReliefShadows`.
pub fn setReliefShadows(backend: *Backend, on: bool) void {
    backend.recorder.scenes.relief_shadows = on;
}

/// Sets how subsurfaces are drawn; see `Renderer.setSubsurfaceScattering`.
pub fn setSubsurfaceScattering(backend: *Backend, scattering: SubsurfaceScattering) void {
    backend.recorder.scenes.subsurface.settings = scattering.clamped();
}

/// The size draw lists are laid out in; see `Renderer.contentSize`.
pub fn contentSize(backend: *const Backend) scaling.Size {
    return backend.content_scaling.contentSize(windowSize(backend.window));
}

/// The pixels of a target of scale 1; see `Renderer.targetSize`.
pub fn targetSize(backend: *Backend) scaling.Size {
    return if (backend.swapchain) |*swapchain| backend.viewFor(swapchain).baseSize() else backend.contentSize();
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

/// Draws `frame` and presents it. Returns false without drawing when the
/// window has no drawable area, unless the frame is shown elsewhere too
/// (`Frame.show`): that never waits for the window, nor needs it.
pub fn drawFrame(backend: *Backend, frame: *const Frame) DrawError!bool {
    const shown_elsewhere = frame.showsElsewhere();
    if (shown_elsewhere != backend.paced_elsewhere) {
        backend.paced_elsewhere = shown_elsewhere;
        backend.stale = backend.stale or backend.vsync;
    }
    const ready = try backend.readySwapchain();
    if (ready == null and !shown_elsewhere) return false;
    const vkd = backend.context.device.api();
    const sync = backend.frames.current();

    const probe = backend.probe;
    const fence_wait = probe.start();
    _ = vkd.waitForFences(&.{sync.done}, .true, std.math.maxInt(u64)) catch |err| return backend.frameFailed("waiting for a frame", err);
    probe.stop(.draw_fence_wait, fence_wait);
    var target: ?WindowImage = null;
    if (shown_elsewhere) if (ready) |swapchain| {
        target = try backend.acquire(swapchain, sync, 0);
    };
    const view = if (ready) |swapchain| view: {
        var view = backend.viewFor(swapchain);
        view.has_window = target != null or !shown_elsewhere;
        break :view view;
    } else windowless_view;
    const slot: u32 = @intCast(backend.frames.index);
    backend.gpu_timers.collect(backend.context, slot, probe);
    // After the fence wait: the GPU is done with this frame's buffers.
    backend.textures.collect(backend.context, &backend.gpu_allocator, backend.frames.submitted);
    backend.meshes.collect(backend.context, &backend.gpu_allocator, backend.frames.submitted);
    try backend.recorder.begin(slot, backend.frames.submitted, if (ready) |swapchain| swapchain.format else Swapchain.usual_format);
    try backend.recorder.prepareQuads(frame, view, probe);
    const prepare = probe.start();
    try backend.recorder.prepareScenes(frame, view, backend.frames.submitted);
    probe.stop(.draw_prepare_scene, prepare);
    if (!shown_elsewhere) {
        const acquiring = probe.start();
        target = try backend.acquire(ready.?, sync, std.math.maxInt(u64)) orelse return false;
        probe.stop(.draw_acquire, acquiring);
    }
    // Reset only once an image is sure to be submitted, or the next wait would hang.
    vkd.resetFences(&.{sync.done}) catch |err| return gpuFailed("resetting a fence", err);

    const record = probe.start();
    backend.recordFrame(sync, frame, target, view) catch |err| return gpuFailed("recording a frame", err);
    probe.stop(.draw_record, record);

    const wait = [_]vk.SemaphoreSubmitInfo{.{
        .semaphore = sync.image_acquired,
        .value = 0,
        .stage_mask = FrameRecorder.acquire_stages,
        .device_index = 0,
    }};
    const window_count: u32 = if (target == null) 0 else 1;
    const signal = [_]vk.SemaphoreSubmitInfo{.{
        .semaphore = if (target) |shown| shown.swapchain.render_finished[shown.index] else .null,
        .value = 0,
        // All commands, so the signal also covers the final layout change for present.
        .stage_mask = .{ .all_commands = true },
        .device_index = 0,
    }};
    const commands = [_]vk.CommandBufferSubmitInfo{.{ .command_buffer = sync.command_buffer, .device_mask = 0 }};
    const submit = probe.start();
    vkd.queueSubmit2(backend.context.device.graphics_queue, &.{.{
        .wait_semaphore_info_count = window_count,
        .p_wait_semaphore_infos = &wait,
        .command_buffer_info_count = commands.len,
        .p_command_buffer_infos = &commands,
        .signal_semaphore_info_count = window_count,
        .p_signal_semaphore_infos = &signal,
    }}, sync.done) catch |err| return backend.frameFailed("submitting a frame", err);
    probe.stop(.draw_submit, submit);
    backend.frames.advance();

    const shown = target orelse return true;
    const present = probe.start();
    defer probe.stop(.draw_present, present);
    const present_result = vkd.queuePresentKHR(backend.context.device.present_queue, &.{
        .wait_semaphore_count = 1,
        .p_wait_semaphores = @ptrCast(&shown.swapchain.render_finished[shown.index]),
        .swapchain_count = 1,
        .p_swapchains = @ptrCast(&shown.swapchain.handle),
        .p_image_indices = @ptrCast(&shown.index),
    }) catch |err| switch (err) {
        error.OutOfDateKHR => {
            backend.stale = true;
            return true;
        },
        else => return backend.frameFailed("presenting a frame", err),
    };
    if (present_result == .suboptimal_khr) backend.stale = true;
    return true;
}

/// The image of the window's a frame is drawn into.
const WindowImage = struct {
    swapchain: *const Swapchain,
    index: u32,
};

/// The view of a frame while the window has no size.
const windowless_view: frame_plan.View = blk: {
    const least: scaling.Size = .{ .width = 1, .height = 1 };
    break :blk .{ .window = least, .content = least, .placement = .{ .src = .full(least), .dst = .full(least) }, .scaled = false, .has_window = false };
};

/// The next image to draw into, waiting `timeout_ns` for it at most. Null
/// when there was none by then, or the window changed and needs new ones.
fn acquire(backend: *Backend, swapchain: *const Swapchain, sync: *const FrameSync.Frame, timeout_ns: u64) DrawError!?WindowImage {
    const acquired = backend.context.device.api().acquireNextImageKHR(swapchain.handle, timeout_ns, sync.image_acquired, .null) catch |err| switch (err) {
        error.OutOfDateKHR => {
            backend.stale = true;
            return null;
        },
        else => return backend.frameFailed("acquiring a swapchain image", err),
    };
    switch (acquired.result) {
        .timeout, .not_ready => return null,
        .suboptimal_khr => backend.stale = true,
        else => {},
    }
    return .{ .swapchain = swapchain, .index = acquired.image_index };
}

/// How a frame reaches the window now. Falls back to drawing sharp (logged
/// once) when the device cannot scale it.
fn viewFor(backend: *Backend, swapchain: *const Swapchain) frame_plan.View {
    const window: scaling.Size = .{ .width = swapchain.extent.width, .height = swapchain.extent.height };
    const content = backend.content_scaling.contentSize(window);
    const placed = scaling.place(content, window, backend.content_scaling.mode);
    const scaled = backend.content_scaling.resolution == .fixed and placed.resamples() and backend.canScale(content);
    return .{ .window = window, .content = content, .placement = placed, .scaled = scaled };
}

fn canScale(backend: *Backend, content: scaling.Size) bool {
    const best = backend.blit_filter orelse {
        warnOnce(&backend.warned_no_blit, "this device cannot blit the window's format; drawing at the window resolution instead (logged once)");
        return false;
    };
    if (backend.content_scaling.filter == .linear and best == .nearest) warnOnce(&backend.warned_no_linear, "linear scaling is not supported for the window's format; using nearest (logged once)");
    const max = backend.context.gpu.properties.limits.max_image_dimension_2d;
    if (content.width <= max and content.height <= max) return true;
    if (!std.meta.eql(backend.refused_size, content)) {
        log.warn(.render, "content size {d}x{d} is over this device's limit of {d}; drawing at the window resolution instead", .{ content.width, content.height, max });
        backend.refused_size = content;
    }
    return false;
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
    const fresh = try Swapchain.init(backend.gpa, context, backend.surface, extent, old, backend.vsync and !backend.paced_elsewhere);
    if (backend.swapchain) |*swapchain| swapchain.deinit(backend.gpa, context);
    backend.swapchain = fresh;
    backend.stale = false;
    backend.blit_filter = fresh.blitFilter(context);
}

fn recordFrame(backend: *Backend, sync: *const FrameSync.Frame, frame: *const Frame, target: ?WindowImage, view: frame_plan.View) !void {
    const vkd = backend.context.device.api();
    const command_buffer = sync.command_buffer;
    try vkd.resetCommandPool(sync.command_pool, .{});
    try vkd.beginCommandBuffer(command_buffer, &.{ .flags = .{ .one_time_submit = true } });
    backend.gpu_timers.begin(vkd, command_buffer, @intCast(backend.frames.index), backend.probe.enabled());
    const upload = backend.probe.start();
    try backend.textures.record(backend.context, &backend.gpu_allocator, command_buffer, backend.frames.index);
    try backend.meshes.record(backend.context, &backend.gpu_allocator, command_buffer, backend.frames.index);
    backend.probe.stop(.draw_upload, upload);
    backend.gpu_timers.mark(vkd, command_buffer, "uploads", "");
    try backend.recorder.record(command_buffer, frame, view, if (target) |shown| .{
        .image = shown.swapchain.images[shown.index],
        .view = shown.swapchain.views[shown.index],
        .extent = shown.swapchain.extent,
        .filter = if (backend.content_scaling.filter == .nearest) .nearest else backend.blit_filter orelse .nearest,
        .accepts_blit = backend.blit_filter != null,
    } else null, &backend.gpu_timers);
    try vkd.endCommandBuffer(command_buffer);
}

/// `gpuFailed` for where a lost device shows, with what the GPU was doing.
fn frameFailed(backend: *const Backend, what: []const u8, err: anyerror) DrawError {
    if (err == error.DeviceLost) {
        const device = &backend.context.device;
        backend.gpu_timers.checkpoints.report(device.api(), device.graphics_queue);
        if (backend.context.gpu.faults) gpu_fault.report(device.api(), &backend.gpu_allocator.addresses);
    }
    return gpuFailed(what, err);
}

fn gpuFailed(what: []const u8, err: anyerror) DrawError {
    log.err(.render, "{s} failed: {t}", .{ what, err });
    return error.GpuFailed;
}
