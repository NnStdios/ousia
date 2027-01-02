//! Turns a frame's passes into Vulkan commands: plans them, puts their data
//! in the frame's memory, and records them with the waits and layout changes
//! between them.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const barrier = @import("barrier.zig");
const depth_buffer = @import("depth.zig");
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const FullscreenPass = @import("FullscreenPass.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuTimers = @import("GpuTimers.zig");
const GroundFogSim = @import("GroundFogSim.zig");
const LooseGroundSim = @import("LooseGroundSim.zig");
const LooseGround = @import("../LooseGround.zig");
const Meshes = @import("Meshes.zig");
const ParticlePool = @import("ParticlePool.zig");
const ParticleView = @import("ParticleView.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const QuadPass = @import("QuadPass.zig");
const ReflectionRays = @import("ReflectionRays.zig");
const ScenePasses = @import("ScenePasses.zig");
const SceneRendering = @import("SceneRendering.zig");
const ShadingRates = @import("ShadingRates.zig");
const LayerTables = @import("LayerTables.zig");
const Shaders = @import("Shaders.zig");
const GlassPass = @import("GlassPass.zig");
const Targets = @import("Targets.zig");
const Textures = @import("Textures.zig");
const Batcher2d = @import("../Batcher2d.zig");
const DrawList = @import("../DrawList.zig");
const HostImage = @import("../HostImage.zig");
const Frame = @import("../Frame.zig");
const Overlay = @import("../Overlay.zig");
const Shader = @import("../Shader.zig");
const Texture = @import("../Texture.zig");
const TracedReflections = @import("../TracedReflections.zig");
const frame_plan = @import("../frame_plan.zig");
const scaling = @import("../scaling.zig");

const SkyPass = @import("SkyPass.zig");
const LightShadowPass = @import("LightShadowPass.zig");
const ShadowDraws = @import("ShadowDraws.zig");
const ShadowImages = @import("ShadowImages.zig");
const SunShadowPass = @import("SunShadowPass.zig");
const scene_constants = @import("scene_constants.zig");
const Sky = @import("../Sky.zig");

const log = core.log;
const State = Targets.State;
const Target = Frame.Target;

/// Owns everything a frame is drawn with but textures and meshes; free with
/// `deinit` once the GPU is idle. Main thread only.
pub const FrameRecorder = @This();

/// Failures that end rendering; the reason is logged before returning.
pub const Error = FrameArena.Error || Targets.Error || PipelineVariants.Error || ScenePasses.Error || SkyPass.Error || SunShadowPass.Error || ParticlePool.Error || GroundFogSim.Error;

/// What the recorder uses and the backend owns; all must outlive it.
pub const Gpu = struct {
    gpa: std.mem.Allocator,
    context: *const Context,
    allocator: *GpuAllocator,
    textures: *Textures,
    meshes: *Meshes,
    layer_tables: LayerTables.Addresses,
    pipeline_cache: vk.PipelineCache,
    warm_up: *PipelineWarmUp,

    fn builder(gpu: Gpu) PipelineVariants.Builder {
        return .{ .gpa = gpu.gpa, .device = &gpu.context.device, .cache = gpu.pipeline_cache, .warm_up = gpu.warm_up, .set_layout = gpu.textures.set_layout };
    }
};

/// The window's image a frame ends up in.
pub const Window = struct {
    image: vk.Image,
    view: vk.ImageView,
    extent: vk.Extent2D,
    /// Scales a `frame_plan.View.scaled` frame.
    filter: vk.Filter,
    /// Whether it can be copied to.
    accepts_blit: bool,
};

/// The stages that first touch the window's image: colour output when
/// drawing straight into it, transfers when an image is copied into it.
pub const acquire_stages: vk.PipelineStageFlags2 = .{ .color_attachment_output = true, .all_transfer = true };

/// The colour around the placed content.
const bar_color: DrawList.Color = .{ 0, 0, 0, 1 };

/// A pass's data, written by `prepare`.
const Prepared = union(enum) {
    nothing,
    /// Index in `scenes.scenes`.
    scene: u32,
    quads: Batcher2d.Range,
};

/// An image passes draw into.
const Surface = struct {
    image: vk.Image,
    view: vk.ImageView,
    extent: vk.Extent2D,
    format: vk.Format,
    state: *State,
    layout: frame_plan.Layout,
    /// Among the bindless textures, when shaders may sample it.
    descriptor: ?u32 = null,
};

gpu: Gpu,
plan: frame_plan.Plan,
targets: Targets,
arena: FrameArena,
batcher: Batcher2d,
quad_pass: QuadPass = .{},
scenes: ScenePasses,
glass: GlassPass,
shading_rates: ShadingRates,
shaders: Shaders,
/// Made with the first frame drawn under a sky.
sky: ?SkyPass = null,
sun_shadows: SunShadowPass,
light_shadows: LightShadowPass,
/// The maps of both, and what draws into them.
shadow_images: ShadowImages,
shadow_draws: ShadowDraws,
/// What of the frame's shadow source may move.
shadow_casters: std.ArrayList(ShadowDraws.Boxed) = .empty,
particles: ParticlePool,
particle_view: ParticleView,
ground_fog: GroundFogSim,
loose_ground: LooseGroundSim,
/// Made with the first frame drawn while `traced_reflections` are on.
rays: ?ReflectionRays = null,
/// See `Renderer.setTracedReflections`.
traced_reflections: TracedReflections = .{},
/// See `Renderer.setTracedGlass`.
traced_glass: bool = false,
/// How far the pipelines of `particles` have come.
particle_pipelines: enum { not_wanted, compiling, ready } = .not_wanted,
/// The kinds of targets scenes with suns' shadow maps are drawn into, their
/// pipelines compiled or being compiled.
shadowed_keys: std.ArrayList(PipelineVariants.Key) = .empty,
/// Whether pipelines of `shadowed_keys` are still being compiled.
compiles_shadows: bool = false,
/// See `Renderer.drawsSunShadows`.
draws_sun_shadows: bool = false,
/// See `setSky`.
wanted_sky: ?Sky = null,
/// Frames submitted, as `begin` was told.
submitted: u64 = 0,
/// The frame slot being recorded.
slot: usize = 0,
prepared: std.ArrayList(Prepared) = .empty,
instances: FrameArena.Piece = undefined,
params: vk.DeviceAddress = 0,
/// Per target, the near plane of the camera whose depth it holds, m.
nears: [Frame.targets_max]f32 = @splat(1),
screen_format: vk.Format = .undefined,
/// The window image's state while a frame is recorded.
window_state: State = .{},
barriers: BarrierBatch = .{},
/// Each set once its problem was logged.
warned_stale_texture: bool = false,
warned_no_blit: bool = false,
warned_bad_keep: bool = false,
warned_many_suns: bool = false,
warned_no_rays: bool = false,

/// A recorder with nothing built yet.
pub fn init(gpu: Gpu) std.mem.Allocator.Error!FrameRecorder {
    var scenes: ScenePasses = try .init(gpu.gpa, gpu.layer_tables);
    errdefer scenes.deinit(gpu.context, gpu.allocator, gpu.builder());
    const shadow_images: ShadowImages = .init(gpu.gpa, gpu.context);
    return .{
        .gpu = gpu,
        .plan = .init(gpu.gpa),
        .targets = .init(gpu.gpa),
        .arena = .init(gpu.gpa, gpu.context, gpu.allocator),
        .batcher = .init(gpu.gpa),
        .scenes = scenes,
        .glass = .init(gpu.gpa),
        .shading_rates = .init(gpu.gpa),
        .sun_shadows = .init(gpu.gpa),
        .light_shadows = .init(gpu.gpa),
        .shadow_images = shadow_images,
        .shadow_draws = .{ .format = shadow_images.format },
        .particles = .init(gpu.gpa),
        .particle_view = .init(gpu.gpa),
        .ground_fog = .init(gpu.gpa),
        .loose_ground = .init(gpu.gpa),
        .shaders = try .init(gpu.gpa),
    };
}

/// Frees everything. The GPU must be idle.
pub fn deinit(recorder: *FrameRecorder) void {
    const gpu = recorder.gpu;
    const builder = gpu.builder();
    recorder.prepared.deinit(gpu.gpa);
    recorder.shaders.deinit(builder);
    recorder.scenes.deinit(gpu.context, gpu.allocator, builder);
    if (recorder.sky) |*sky| sky.deinit(gpu.context, gpu.allocator, builder);
    recorder.sun_shadows.deinit(gpu.context, gpu.allocator, &recorder.shadow_images);
    recorder.light_shadows.deinit(gpu.context, gpu.allocator, &recorder.shadow_images);
    recorder.shadow_images.deinit(gpu.context, gpu.allocator);
    recorder.shadow_draws.deinit(builder);
    recorder.shadow_casters.deinit(gpu.gpa);
    recorder.shadowed_keys.deinit(gpu.gpa);
    recorder.particles.deinit(gpu.context, gpu.allocator);
    recorder.particle_view.deinit(gpu.context, gpu.allocator);
    recorder.ground_fog.deinit(gpu.context, gpu.allocator);
    recorder.loose_ground.deinit(gpu.context, gpu.allocator);
    if (recorder.rays) |*rays| rays.deinit(gpu.context, gpu.allocator);
    recorder.glass.deinit(gpu.context, gpu.allocator);
    recorder.shading_rates.deinit(gpu.context, gpu.allocator);
    recorder.quad_pass.deinit(builder);
    recorder.batcher.deinit();
    recorder.arena.deinit();
    recorder.targets.deinit(gpu.context, gpu.allocator);
    recorder.plan.deinit();
}

/// Draws `sky` behind the scenes of frames from the next, lighting them; null draws none.
pub fn setSky(recorder: *FrameRecorder, sky: ?Sky) void {
    recorder.wanted_sky = sky;
}

/// Creates a shader; see `Renderer.createShader`.
pub fn createShader(recorder: *FrameRecorder, desc: Shader.Desc) Shaders.Error!Shader {
    return recorder.shaders.create(desc);
}

/// Replaces the overlays; see `Renderer.setOverlays`.
pub fn setOverlays(recorder: *FrameRecorder, overlays: ?Overlay.Shaders, submitted: u64, warm_up: *PipelineWarmUp) Shaders.Error!void {
    return recorder.shaders.setOverlays(overlays, submitted, warm_up);
}

/// Adds every pipeline `frame` draws with to `warm_up`, but those for suns'
/// shadows only once a sun cast any, as they take as long as all others, and
/// those tracing rays, which are compiled once something needs them.
pub fn warmUp(recorder: *FrameRecorder, frame: *const Frame, view: frame_plan.View, screen_format: vk.Format, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    const builder = recorder.gpu.builder();
    try recorder.plan.build(frame, view);
    for (recorder.plan.groups.items) |group| {
        if (group.copy or group.keep) continue;
        const key = targetKey(frame, group, screen_format);
        for (frame.passes.items[group.first..][0..group.count], group.first..) |*pass, i| {
            if (recorder.plan.isLive(i)) switch (pass.work) {
                .scene => |work| {
                    if (showsParticles(work.list, work.parts)) try recorder.warmUpParticles(key, warm_up);
                    try recorder.scenes.warmUp(builder, &recorder.shaders, key, warm_up);
                    if (work.light == .all) try recorder.shadow_draws.warmUp(builder, warm_up);
                    if (recorder.isShadowed(key)) try recorder.warmUpShadowed(key, warm_up);
                },
                .quads => try recorder.quad_pass.warmUp(builder, &recorder.shaders, QuadPass.pipelineKey(key.color_format, key.depth_format), warm_up),
                .fullscreen => |work| try recorder.shaders.warmUp(builder, work.shader, .fullscreen, FullscreenPass.pipelineKey(key.color_format, work.blend), warm_up),
                .copy, .keep, .show => unreachable, // a group of its own
            };
        }
    }
}

/// Adds what moves, orders, and draws particles into targets like `key` to `warm_up`.
fn warmUpParticles(recorder: *FrameRecorder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    try recorder.particles.warmUp(warm_up);
    try recorder.particle_view.warmUp(warm_up);
    try recorder.scenes.particle_pass.warmUp(recorder.gpu.builder(), key, warm_up);
}

fn targetKey(frame: *const Frame, group: frame_plan.Group, screen_format: vk.Format) PipelineVariants.Key {
    return .{
        .color_format = Targets.vulkanFormat(frame.targetInfo(group.color).desc.format, screen_format),
        .depth_format = if (group.depth) |depth| Targets.vulkanFormat(frame.targetInfo(depth).desc.format, screen_format) else .undefined,
    };
}

fn isShadowed(recorder: *const FrameRecorder, key: PipelineVariants.Key) bool {
    for (recorder.shadowed_keys.items) |known| if (std.meta.eql(known, key)) return true;
    return false;
}

/// Adds what draws scenes reading suns' shadow maps into targets like `key`, to `warm_up`.
fn warmUpShadowed(recorder: *FrameRecorder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    const builder = recorder.gpu.builder();
    try recorder.scenes.warmUpLit(builder, &recorder.shaders, key.litBySuns(true), warm_up);
}

/// Whether `frame` can draw suns' shadows without waiting for pipelines. The
/// first time a sun casts any into a kind of target, compiles what that
/// needs in the background, taking seconds without the pipeline cache.
fn readyShadows(recorder: *FrameRecorder, frame: *const Frame) std.mem.Allocator.Error!bool {
    const warm_up = recorder.gpu.warm_up;
    const sky = recorder.wanted_sky orelse return false;
    if (!recorder.sun_shadows.settings.enabled or !sky.hasShadowedSun()) return false;
    for (recorder.plan.groups.items) |group| {
        if (group.copy or group.keep) continue;
        const key = targetKey(frame, group, recorder.screen_format);
        if (key.isMask() or recorder.isShadowed(key)) continue;
        for (frame.passes.items[group.first..][0..group.count], group.first..) |*pass, i| {
            if (pass.work != .scene or !recorder.plan.isLive(i)) continue;
            try recorder.shadowed_keys.append(recorder.gpu.gpa, key);
            try recorder.warmUpShadowed(key, warm_up);
            warm_up.start();
            recorder.compiles_shadows = true;
            break;
        }
    }
    if (recorder.compiles_shadows and warm_up.progress().isDone()) recorder.compiles_shadows = false;
    return !recorder.compiles_shadows;
}

/// Frees what no frame in flight uses any more and takes over frame slot
/// `slot`, whose fence was waited for, `submitted` frames in.
pub fn begin(recorder: *FrameRecorder, slot: usize, submitted: u64, screen_format: vk.Format) Error!void {
    recorder.screen_format = screen_format;
    recorder.submitted = submitted;
    recorder.slot = slot;
    recorder.particles.collect(recorder.gpu.context, recorder.gpu.allocator, slot, submitted);
    recorder.shadow_images.collect(recorder.gpu.context, recorder.gpu.allocator, submitted);
    recorder.ground_fog.collect(recorder.gpu.context, recorder.gpu.allocator, submitted);
    recorder.loose_ground.collect(recorder.gpu.context, recorder.gpu.allocator, submitted);
    recorder.scenes.ground_fog_pass.targets.freeUnused(recorder.gpu.context, recorder.gpu.allocator, submitted);
    recorder.scenes.subsurface.targets.freeUnused(recorder.gpu.context, recorder.gpu.allocator, submitted);
    recorder.scenes.hidden_pass.begin(recorder.gpu.context, recorder.gpu.allocator, submitted);
    recorder.glass.collect(recorder.gpu.context, recorder.gpu.allocator, submitted);
    recorder.shading_rates.freeUnused(recorder.gpu.context, recorder.gpu.allocator, submitted);
    recorder.shaders.collect(recorder.gpu.builder(), submitted);
    try recorder.arena.reset(slot);
}

/// Batches the frame's 2D and copies it and the passes' parameters to the GPU's memory.
pub fn prepareQuads(recorder: *FrameRecorder, frame: *const Frame, view: frame_plan.View, probe: core.FrameProfile.Probe) Error!void {
    const batch = probe.start();
    const gpa = recorder.gpu.gpa;
    try recorder.plan.build(frame, view);
    try recorder.prepared.resize(gpa, frame.passes.items.len);
    @memset(recorder.prepared.items, .nothing);
    recorder.batcher.reset();
    for (frame.passes.items, recorder.prepared.items, 0..) |*pass, *prepared, i| {
        if (pass.work != .quads or !recorder.plan.isLive(i)) continue;
        prepared.* = .{ .quads = try recorder.batcher.append(pass.work.quads, recorder) };
    }
    probe.stop(.draw_batch, batch);
    const upload = probe.start();
    recorder.instances = try recorder.arena.write(std.mem.sliceAsBytes(recorder.batcher.instances.items));
    recorder.params = (try recorder.arena.write(frame.params.items)).address;
    probe.stop(.draw_upload, upload);
}

/// Copies the frame's 3D scenes to the GPU's memory and readies its images.
pub fn prepareScenes(recorder: *FrameRecorder, frame: *const Frame, view: frame_plan.View, submitted: u64) Error!void {
    const gpu = recorder.gpu;
    recorder.scenes.reset();
    recorder.draws_sun_shadows = try recorder.readyShadows(frame);
    try recorder.readySky();
    try recorder.prepareParticles(frame);
    const sky = if (recorder.sky) |*sky| sky.wanted else null;
    const source = recorder.shadowSource(frame);
    if (source) |from| try ShadowDraws.findCasters(gpu.gpa, &recorder.shadow_casters, from.list, gpu.meshes);
    const moving = recorder.shadow_casters.items;
    try recorder.sun_shadows.prepare(gpu.context, gpu.allocator, &recorder.shadow_images, gpu.textures, &recorder.arena, moving, sky, source, submitted);
    recorder.scenes.sun_shadows = &recorder.sun_shadows;
    try recorder.light_shadows.prepare(gpu.context, gpu.allocator, &recorder.shadow_images, gpu.textures, &recorder.arena, moving, if (recorder.scenes.dynamic_lights_max == 0) null else source, submitted);
    recorder.scenes.light_shadows = &recorder.light_shadows;
    try recorder.ground_fog.prepare(gpu.context, gpu.allocator, gpu.builder(), gpu.textures, &recorder.arena, recorder.fogAround(frame));
    recorder.scenes.ground_fog = &recorder.ground_fog;
    const shown = recorder.looseGroundShown(frame);
    try recorder.loose_ground.prepare(gpu.context, gpu.allocator, gpu.builder(), &gpu.meshes.uploads, gpu.textures, &recorder.arena, if (shown) |at| at.eye else null, if (shown) |at| at.draw else null);
    recorder.scenes.loose_ground = &recorder.loose_ground;
    try recorder.readyRays(submitted);
    for (frame.passes.items, recorder.prepared.items, 0..) |*pass, *prepared, i| {
        if (pass.work != .scene or !recorder.plan.isLive(i)) continue;
        const work = pass.work.scene;
        const camera = work.camera orelse work.list.camera orelse continue;
        const content = view.layout(frame.targetInfo(pass.output).desc.size).content;
        const scene = try recorder.scenes.prepare(gpu.context, gpu.allocator, &recorder.arena, gpu.meshes, gpu.textures, work.list, camera, content, if (work.dim) work.list.sceneBrightness() else 1, work.light, submitted);
        // The window's own image cannot be copied, so glass drawn into it is not peeled.
        const peeled = recorder.plan.imageOf(pass.output) != null;
        if (showsParticles(work.list, work.parts)) try recorder.scenes.prepareParticles(gpu.context, gpu.allocator, &recorder.arena, scene, peeled, submitted);
        prepared.* = .{ .scene = scene };
    }
    if (recorder.scenes.rays) |rays| try rays.readyScratch(gpu.context, gpu.allocator, submitted);
    try recorder.targets.ready(gpu.context, gpu.allocator, gpu.textures, recorder.plan.images.items, recorder.screen_format, submitted);
}

/// Readies what the frame does to the particles, if a scene shows them. The
/// first time one does, what that needs is compiled in the background, and
/// particles wait for it, those played meanwhile growing older.
fn prepareParticles(recorder: *FrameRecorder, frame: *const Frame) Error!void {
    const gpu = recorder.gpu;
    const particles = &recorder.particles;
    recorder.scenes.particle_view = null;
    if (!try recorder.readyParticles(frame)) {
        particles.skip();
        recorder.particle_view.skip();
        return;
    }
    try particles.prepare(gpu.context, gpu.allocator, gpu.builder(), gpu.textures, &recorder.arena, recorder.submitted);
    try recorder.particle_view.begin(gpu.context, gpu.allocator, gpu.builder(), particles.living(), &particles.bursts, recorder.submitted);
    recorder.scenes.particle_view = &recorder.particle_view;
}

/// Whether `frame` shows particles, and can without waiting for pipelines.
fn readyParticles(recorder: *FrameRecorder, frame: *const Frame) std.mem.Allocator.Error!bool {
    const warm_up = recorder.gpu.warm_up;
    var shown = false;
    for (recorder.plan.groups.items) |group| {
        if (group.copy or group.keep) continue;
        for (frame.passes.items[group.first..][0..group.count], group.first..) |*pass, i| {
            if (pass.work != .scene or !recorder.plan.isLive(i) or !showsParticles(pass.work.scene.list, pass.work.scene.parts)) continue;
            shown = true;
            if (recorder.particle_pipelines == .not_wanted) try recorder.warmUpParticles(targetKey(frame, group, recorder.screen_format), warm_up);
        }
    }
    if (!shown) return false;
    if (recorder.particle_pipelines == .not_wanted) {
        warm_up.start();
        recorder.particle_pipelines = .compiling;
    }
    if (recorder.particle_pipelines == .compiling and warm_up.progress().isDone()) recorder.particle_pipelines = .ready;
    return recorder.particle_pipelines == .ready;
}

fn showsParticles(list: *const DrawList, parts: Frame.Parts) bool {
    return list.particles and parts.sprites;
}

/// Hands what traces rays to the scenes while reflections, lights'
/// shadows, or glass are to be traced, made the first time they are.
fn readyRays(recorder: *FrameRecorder, submitted: u64) ReflectionRays.Error!void {
    const gpu = recorder.gpu;
    const settings = recorder.traced_reflections;
    const shades_lights = recorder.light_shadows.settings.enabled and recorder.light_shadows.settings.traced;
    const asked = settings.on or shades_lights or recorder.traced_glass;
    const wanted = asked and gpu.context.gpu.ray_queries;
    if (asked and !wanted and !recorder.warned_no_rays) {
        log.info(.render, "this GPU cannot trace rays, so shiny surfaces mirror only reflection probes, lights' shadows are read from maps, and glass bends the screen's picture (logged once)", .{});
        recorder.warned_no_rays = true;
    }
    if (wanted and recorder.rays == null) recorder.rays = .init(gpu.gpa, gpu.context);
    recorder.scenes.rays = null;
    const rays = if (recorder.rays) |*rays| rays else return;
    rays.settings = settings;
    rays.shades_lights = shades_lights;
    rays.bends_glass = recorder.traced_glass;
    try rays.begin(gpu.context, gpu.allocator, gpu.meshes, submitted);
    if (wanted and try rays.ready(gpu.builder())) recorder.scenes.rays = rays;
}

/// See `Renderer.readsBlocker`.
pub fn readsBlocker(recorder: *const FrameRecorder) bool {
    return recorder.traced_reflections.on and !recorder.traced_reflections.map and !recorder.traced_glass and recorder.gpu.context.gpu.ray_queries;
}

/// Makes the sky's pass if a sky is wanted for the first time, and hands it to the scenes.
fn readySky(recorder: *FrameRecorder) SkyPass.Error!void {
    const gpu = recorder.gpu;
    if (recorder.wanted_sky != null and recorder.sky == null) {
        recorder.sky = try .init(gpu.gpa, gpu.context, gpu.allocator, gpu.textures, gpu.pipeline_cache);
    }
    recorder.scenes.sky = null;
    const sky = if (recorder.sky) |*sky| sky else return;
    const wanted = recorder.wanted_sky orelse {
        sky.wanted = null;
        return;
    };
    const shadows = recorder.draws_sun_shadows;
    sky.wanted = wanted.drawable(shadows);
    recorder.scenes.sky = sky;
    if (shadows and !recorder.warned_many_suns and !std.meta.eql(wanted, sky.wanted.?)) {
        log.warn(.render, "only {d} suns of a sky cast shadows at once; the others light softly (logged once)", .{Sky.shadowed_suns_max});
        recorder.warned_many_suns = true;
    }
}

/// The scene the shadow maps are drawn for and around: the first with all its
/// light and a world, else the first.
fn shadowSource(recorder: *const FrameRecorder, frame: *const Frame) ?ShadowDraws.Source {
    var first: ?ShadowDraws.Source = null;
    for (frame.passes.items, 0..) |*pass, i| {
        if (pass.work != .scene or !recorder.plan.isLive(i)) continue;
        const work = pass.work.scene;
        const camera = work.camera orelse work.list.camera orelse continue;
        const eye = scene_constants.cameraPosition(camera.view);
        const source: ShadowDraws.Source = .{ .list = work.list, .camera = .{ .x = eye[0], .y = eye[1], .z = eye[2] } };
        if (work.light == .all and work.parts.world and work.list.world != null) return source;
        if (first == null) first = source;
    }
    return first;
}

/// What the ground fogs of `frame` move by and are lit by: the first scene
/// showing them. Null when none does.
fn fogAround(recorder: *const FrameRecorder, frame: *const Frame) ?GroundFogSim.Around {
    for (frame.passes.items, 0..) |*pass, i| {
        if (pass.work != .scene or !recorder.plan.isLive(i)) continue;
        const work = pass.work.scene;
        if (!showsGroundFog(work.list, work.light, work.parts)) continue;
        return .{
            .list = work.list,
            .sky = if (recorder.scenes.sky) |sky| sky.lightAddress() else 0,
            .suns = recorder.sun_shadows.forScene(work.list, work.light),
            .light_shadows = recorder.light_shadows.forScene(work.list, work.light),
            .dynamic_lights_max = recorder.scenes.dynamic_lights_max,
        };
    }
    return null;
}

/// How the first scene showing loose ground does, and where it is seen from; null when none does.
fn looseGroundShown(recorder: *const FrameRecorder, frame: *const Frame) ?struct { eye: core.math.Vec3, draw: *const LooseGround.Draw } {
    for (frame.passes.items, 0..) |*pass, i| {
        if (pass.work != .scene or !recorder.plan.isLive(i)) continue;
        const work = pass.work.scene;
        const draw = if (work.list.loose_ground) |*draw| draw else continue;
        if (work.light != .all or !work.parts.world) continue;
        const camera = work.camera orelse work.list.camera orelse continue;
        const eye = scene_constants.cameraPosition(camera.view);
        return .{ .eye = .{ .x = eye[0], .y = eye[1], .z = eye[2] }, .draw = draw };
    }
    return null;
}

fn showsGroundFog(list: *const DrawList, light: Frame.SceneLight, parts: Frame.Parts) bool {
    return list.ground_fog and light == .all and parts.world;
}

/// Draws the shadow maps the frame's scenes read.
fn recordShadows(recorder: *FrameRecorder, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, timers: *GpuTimers) Error!void {
    if (!recorder.sun_shadows.hasShadows() and recorder.light_shadows.source == null) return;
    const list = (recorder.sun_shadows.source orelse recorder.light_shadows.source.?).list;
    const scene = recorder.scenes.find(list) orelse return;
    const gpu = recorder.gpu;
    var drawing = try recorder.shadow_draws.begin(vkd, command_buffer, gpu.builder(), gpu.textures, gpu.meshes, list, scene.draws, scene.skinned);
    recorder.sun_shadows.record(&drawing, timers);
    recorder.light_shadows.record(&drawing, timers);
}

/// Records the prepared frame, leaving `window` ready to present.
pub fn record(recorder: *FrameRecorder, command_buffer: vk.CommandBuffer, frame: *const Frame, view: frame_plan.View, window: ?Window, timers: *GpuTimers) Error!void {
    const vkd = recorder.gpu.context.device.api();
    recorder.window_state = .{ .stage = acquire_stages };
    const r: Recording = .{ .vkd = vkd, .command_buffer = command_buffer, .frame = frame, .view = view, .window = window, .timers = timers };
    if (recorder.sky) |*sky| {
        sky.update(vkd, command_buffer, recorder.gpu.textures);
        timers.mark(vkd, command_buffer, "sky", "");
    }
    try recorder.recordShadows(vkd, command_buffer, timers);
    recorder.ground_fog.record(vkd, command_buffer, recorder.gpu.textures, timers);
    recorder.loose_ground.record(vkd, command_buffer, recorder.gpu.textures, timers);
    if (recorder.scenes.rays) |rays| try rays.record(vkd, command_buffer, timers);
    recorder.particles.record(vkd, command_buffer, timers);
    recorder.particle_view.record(vkd, command_buffer, timers);
    recorder.particles.recordCounts(vkd, command_buffer, recorder.slot);
    var screen_drawn = false;
    for (recorder.plan.groups.items) |group| {
        if (group.color == Target.screen) screen_drawn = true;
        if (group.copy) {
            recorder.recordCopy(r, group);
        } else if (group.keep) {
            switch (frame.passes.items[group.first].work) {
                .keep => recorder.recordKeep(r, group),
                .show => |into| recorder.recordShow(r, group, into),
                else => unreachable, // nothing else leaves the frame
            }
        } else {
            try recorder.recordGroup(r, group);
        }
    }
    const shown_in = window orelse return;
    if (recorder.plan.own_screen and screen_drawn and shown_in.accepts_blit) {
        recorder.recordBlit(r);
    } else if (recorder.plan.own_screen or !screen_drawn) {
        if (recorder.plan.own_screen and screen_drawn and !recorder.warned_no_blit) {
            log.warn(.render, "this device cannot copy to the window, so a frame whose passes read the screen is not shown (logged once)", .{});
            recorder.warned_no_blit = true;
        }
        recorder.clearWindow(r);
    }
    recorder.useWindow(r, .{ .layout = .present_src_khr }, false);
}

/// What one call of `record` works with.
const Recording = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    frame: *const Frame,
    view: frame_plan.View,
    /// Null when the window has no image, and then no pass draws into it.
    window: ?Window,
    timers: *GpuTimers,
};

fn surface(recorder: *FrameRecorder, r: Recording, target: Target) Surface {
    const layout = r.view.layout(r.frame.targetInfo(target).desc.size);
    const planned = recorder.plan.imageOf(target) orelse return .{
        .image = r.window.?.image,
        .view = r.window.?.view,
        .extent = r.window.?.extent,
        .format = recorder.screen_format,
        .state = &recorder.window_state,
        .layout = .{ .content = r.view.content, .placement = r.view.placement },
    };
    const image = recorder.targets.get(planned);
    return .{
        .image = image.handle,
        .view = image.view,
        .extent = image.extent(),
        .format = image.format,
        .state = &image.state,
        .layout = layout,
        .descriptor = if (image.sampled) Textures.targetDescriptor(image.slot) else null,
    };
}

fn recordGroup(recorder: *FrameRecorder, r: Recording, planned: frame_plan.Group) Error!void {
    var group = planned;
    const color = recorder.surface(r, group.color);
    recorder.barriers.use(color.image, color.state, .{ .color = true }, .color, group.color_load != .load);
    const depth = if (group.depth) |target| recorder.surface(r, target) else null;
    if (depth) |surface_| if (try recorder.recordHider(r, group, color.layout, surface_)) {
        group.depth_load = .load;
    };
    if (depth) |surface_| recorder.barriers.use(surface_.image, surface_.state, .{ .depth = true }, .depth, group.depth_load != .load);
    for (r.frame.passes.items[group.first..][0..group.count], group.first..) |*pass, i| {
        if (!recorder.plan.isLive(i)) continue;
        for (pass.readTargets()) |read| recorder.useTarget(read, .sampled, false);
    }
    recorder.barriers.flush(r.vkd, r.command_buffer);
    const shading_rates = try recorder.shadingRates(r, group, color.extent);

    const bars = group.color == Target.screen and recorder.plan.imageOf(.screen) == null and r.view.placement.hasBars(r.view.window);
    const clear_color = if (group.color == Target.screen) r.frame.clear_color else r.frame.targetInfo(group.color).desc.clear;
    var stored = group;
    stored.depth_store = group.depth_store or recorder.mayPause(r.frame, group);
    beginRendering(r, color, if (bars) bar_color else clear_color, depth, stored, if (shading_rates) |*rates| rates else null);
    if (bars and group.color_load == .clear) {
        r.vkd.cmdClearAttachments(r.command_buffer, &.{.{
            .aspect_mask = .{ .color = true },
            .color_attachment = 0,
            .clear_value = .{ .color = .{ .float_32 = clear_color } },
        }}, &.{.{ .rect = rect2d(r.view.placement.dst), .base_array_layer = 0, .layer_count = 1 }});
    }
    const key: PipelineVariants.Key = .{
        .color_format = color.format,
        .depth_format = if (depth) |surface_| surface_.format else .undefined,
    };
    for (r.frame.passes.items[group.first..][0..group.count], group.first..) |*pass, i| {
        if (recorder.plan.isLive(i)) try recorder.recordPass(r, pass, recorder.prepared.items[i], key, color, depth);
    }
    r.vkd.cmdEndRendering(r.command_buffer);
}

/// Before `group` is drawn, draws the depth of its first scene's world alone into `into`, and has what that hides left
/// out of the scene. Whether it did; nothing is drawn otherwise.
fn recordHider(recorder: *FrameRecorder, r: Recording, group: frame_plan.Group, layout: frame_plan.Layout, into: Surface) Error!bool {
    const pass = &r.frame.passes.items[group.first];
    const prepared = recorder.prepared.items[group.first];
    const slot = into.descriptor orelse return false;
    if (group.depth_load != .clear or pass.work != .scene or prepared != .scene) return false;
    const gpu = recorder.gpu;
    const pipeline = try recorder.scenes.hiderFor(gpu.builder(), prepared.scene, pass.work.scene.parts, into.format, gpu.textures) orelse return false;
    SceneRendering.use(r.vkd, r.command_buffer, into.image, into.state, .{ .depth = true }, .depth, 1);
    var attachment = SceneRendering.attachment(into.view, State.depth.layout);
    attachment.load_op = .clear;
    attachment.clear_value = .{ .depth_stencil = .{ .depth = depth_buffer.clear_depth, .stencil = 0 } };
    SceneRendering.begin(r.vkd, r.command_buffer, .{ .offset = .{ .x = 0, .y = 0 }, .extent = into.extent }, &.{}, &attachment);
    hideUnseen(r, pass.work.scene.unseen, into.extent);
    recorder.scenes.recordHider(pipeline, prepared.scene, r.vkd, r.command_buffer, gpu.meshes, gpu.textures, layout);
    r.vkd.cmdEndRendering(r.command_buffer);
    r.timers.mark(r.vkd, r.command_buffer, pass.label, "world depth");
    SceneRendering.use(r.vkd, r.command_buffer, into.image, into.state, .{ .depth = true }, .computed_from, 1);
    try recorder.scenes.leaveOutHidden(prepared.scene, .{
        .vkd = r.vkd,
        .command_buffer = r.command_buffer,
        .context = gpu.context,
        .allocator = gpu.allocator,
        .arena = &recorder.arena,
        .textures = gpu.textures,
        .submitted = recorder.submitted,
    }, slot, into.extent, layout);
    r.timers.mark(r.vkd, r.command_buffer, pass.label, "what is hidden");
    return true;
}

/// How large to shade fragments in `group`, as its first scene that says so wants it.
fn shadingRates(recorder: *FrameRecorder, r: Recording, group: frame_plan.Group, extent: vk.Extent2D) Error!?vk.RenderingFragmentShadingRateAttachmentInfoKHR {
    for (r.frame.passes.items[group.first..][0..group.count], group.first..) |*pass, i| {
        if (pass.work != .scene or !recorder.plan.isLive(i)) continue;
        const coarse = pass.work.scene.coarse orelse continue;
        return recorder.shading_rates.get(recorder.gpu.context, recorder.gpu.allocator, &recorder.arena, r.command_buffer, coarse, extent, recorder.submitted);
    }
    return null;
}

/// Whether a pass of `group` may pause its rendering, to go on with the depth it left.
fn mayPause(recorder: *const FrameRecorder, frame: *const Frame, group: frame_plan.Group) bool {
    for (frame.passes.items[group.first..][0..group.count], recorder.prepared.items[group.first..][0..group.count], group.first..) |*pass, prepared, i| {
        if (pass.work == .scene and prepared == .scene and recorder.plan.isLive(i) and recorder.scenes.mayPause(prepared.scene)) return true;
    }
    return false;
}

fn recordPass(recorder: *FrameRecorder, r: Recording, pass: *const Frame.Pass, prepared: Prepared, key: PipelineVariants.Key, color: Surface, depth: ?Surface) Error!void {
    const gpu = recorder.gpu;
    const layout = color.layout;
    switch (pass.work) {
        .scene => |work| {
            if (prepared != .scene) return;
            recorder.nears[pass.depth.?.index] = recorder.scenes.scenes.items[prepared.scene].camera.near;
            if (depth != null) hideUnseen(r, work.unseen, color.extent);
            const rendering = sceneRendering(key, color, depth);
            const scene_gpu: GlassPass.Gpu = .{ .context = gpu.context, .allocator = gpu.allocator, .textures = gpu.textures, .pipeline_cache = gpu.pipeline_cache, .submitted = recorder.submitted };
            if (glassCanCopy(key, color, depth)) recorder.glass.beginScene(scene_gpu, rendering.?);
            defer recorder.glass.endScene();
            try recorder.scenes.record(gpu.builder(), key, prepared.scene, .{
                .vkd = r.vkd,
                .command_buffer = r.command_buffer,
                .meshes = gpu.meshes,
                .textures = gpu.textures,
                .shaders = &recorder.shaders,
                .arena = &recorder.arena,
                .timers = r.timers,
                .layout = layout,
                .parts = work.parts,
                .label = pass.label,
                .glass = &recorder.glass,
                .rendering = rendering,
                .gpu = scene_gpu,
                .extent = color.extent,
            });
        },
        .quads => {
            const quad_key = QuadPass.pipelineKey(key.color_format, key.depth_format);
            const batches = recorder.batcher.batches.items[prepared.quads.first..][0..prepared.quads.count];
            try recorder.quad_pass.record(gpu.builder(), &recorder.shaders, quad_key, r.vkd, r.command_buffer, gpu.textures, batches, recorder.instances, layout.placement);
            r.timers.mark(r.vkd, r.command_buffer, pass.label, "");
        },
        .fullscreen => |work| {
            const full_key = FullscreenPass.pipelineKey(key.color_format, work.blend);
            const pipeline = try recorder.shaders.pipeline(gpu.builder(), work.shader, .fullscreen, full_key) orelse return;
            const area = areaPixels(layout.placement.dst, work.area);
            var constants: FullscreenPass.Constants = .{
                .params = if (work.params_len == 0) 0 else recorder.params + work.params_start,
                .pixel = .{ 1 / @as(f32, @floatFromInt(area.extent.width)), 1 / @as(f32, @floatFromInt(area.extent.height)) },
            };
            for (pass.readTargets(), 0..) |read, i| {
                constants.reads[i] = Textures.targetDescriptor(recorder.targets.get(recorder.plan.imageOf(read).?).slot);
                constants.nears[i] = recorder.nears[read.index];
            }
            FullscreenPass.record(pipeline, r.vkd, r.command_buffer, gpu.textures.set, constants, area);
            r.timers.mark(r.vkd, r.command_buffer, pass.label, "");
        },
        .copy, .keep, .show => unreachable, // a group of its own
    }
}

/// Puts something as near as can be before the parts nobody will see, so that
/// everything drawn later is hidden there before it is shaded.
fn hideUnseen(r: Recording, unseen: []const scaling.Rect, extent: vk.Extent2D) void {
    const nearest = [_]vk.ClearAttachment{.{ .aspect_mask = .{ .depth = true }, .color_attachment = 0, .clear_value = .{ .depth_stencil = .{ .depth = 1 - depth_buffer.clear_depth, .stencil = 0 } } }};
    var rects: [64]vk.ClearRect = undefined;
    var count: usize = 0;
    for (unseen) |rect| {
        if (rect.width == 0 or rect.height == 0 or rect.x + rect.width > extent.width or rect.y + rect.height > extent.height) continue;
        rects[count] = .{
            .rect = .{ .offset = .{ .x = @intCast(rect.x), .y = @intCast(rect.y) }, .extent = .{ .width = rect.width, .height = rect.height } },
            .base_array_layer = 0,
            .layer_count = 1,
        };
        count += 1;
        if (count < rects.len) continue;
        r.vkd.cmdClearAttachments(r.command_buffer, &nearest, &rects);
        count = 0;
    }
    if (count > 0) r.vkd.cmdClearAttachments(r.command_buffer, &nearest, rects[0..count]);
}

/// Whether glass in a scene drawn into `color` can read a copy of it,
/// which is made by sampling it.
fn glassCanCopy(key: PipelineVariants.Key, color: Surface, depth: ?Surface) bool {
    return !key.isMask() and depth != null and color.descriptor != null;
}

/// What a pass in the middle of a scene goes on with after pausing it; null
/// for masks and scenes without a depth. It goes on shading every pixel, as
/// glass and skin then compare themselves with what single pixels hold.
fn sceneRendering(key: PipelineVariants.Key, color: Surface, depth: ?Surface) ?SceneRendering {
    if (key.isMask()) return null;
    return .{ .color = sceneAttachment(color), .depth = sceneAttachment(depth orelse return null), .extent = color.extent };
}

fn sceneAttachment(surface_: Surface) SceneRendering.Attachment {
    return .{ .image = surface_.image, .view = surface_.view, .format = surface_.format, .state = surface_.state, .descriptor = surface_.descriptor };
}

fn recordCopy(recorder: *FrameRecorder, r: Recording, group: frame_plan.Group) void {
    const pass = &r.frame.passes.items[group.first];
    const source = pass.reads[0];
    recorder.useTarget(source, .copy_from, false);
    recorder.useTarget(pass.output, .copy_to, true);
    recorder.barriers.flush(r.vkd, r.command_buffer);
    recorder.nears[pass.output.index] = recorder.nears[source.index];
    const from = recorder.targets.get(recorder.plan.imageOf(source).?);
    const to = recorder.targets.get(recorder.plan.imageOf(pass.output).?);
    const layers: vk.ImageSubresourceLayers = .{ .aspect_mask = from.aspect(), .mip_level = 0, .base_array_layer = 0, .layer_count = 1 };
    const regions = [_]vk.ImageCopy2{.{
        .src_subresource = layers,
        .src_offset = .{ .x = 0, .y = 0, .z = 0 },
        .dst_subresource = layers,
        .dst_offset = .{ .x = 0, .y = 0, .z = 0 },
        .extent = .{ .width = from.desc.size.width, .height = from.desc.size.height, .depth = 1 },
    }};
    r.vkd.cmdCopyImage2(r.command_buffer, &.{
        .src_image = from.handle,
        .src_image_layout = .transfer_src_optimal,
        .dst_image = to.handle,
        .dst_image_layout = .transfer_dst_optimal,
        .region_count = regions.len,
        .p_regions = &regions,
    });
    r.timers.mark(r.vkd, r.command_buffer, pass.label, "");
}

/// Copies a target into a cubemap's face and level, and fills its smaller
/// levels by halving when asked. The whole cube is shader-readable again after.
fn recordKeep(recorder: *FrameRecorder, r: Recording, group: frame_plan.Group) void {
    const pass = &r.frame.passes.items[group.first];
    const work = pass.work.keep;
    const source = pass.reads[0];
    const from = recorder.targets.get(recorder.plan.imageOf(source).?);
    const cube = recorder.gpu.textures.cubeTarget(work.into) orelse return recorder.warnBadKeep(pass.label, "its texture is not a live cubemap");
    if (work.level >= cube.level_count) return recorder.warnBadKeep(pass.label, "the cubemap has no such level");
    const size = Texture.levelSize(cube.size, work.level);
    if (from.desc.size.width != size or from.desc.size.height != size) return recorder.warnBadKeep(pass.label, "the target is not the size of that level");

    recorder.useTarget(source, .copy_from, false);
    recorder.barriers.flush(r.vkd, r.command_buffer);
    const face: u32 = @backingInt(work.face);
    const all_levels = cube.level_count;
    barrier.transition(r.vkd, r.command_buffer, cube.image, .{
        .src_stage_mask = .{ .fragment_shader = true, .all_transfer = true },
        .src_access_mask = .{ .transfer_write = true },
        .dst_stage_mask = .{ .all_transfer = true },
        .dst_access_mask = .{ .transfer_write = true, .transfer_read = true },
        .old_layout = if (cube.written.*) .read_only_optimal else .undefined,
        .new_layout = .transfer_dst_optimal,
        .level_count = all_levels,
        .layer_count = 6,
    });
    const regions = [_]vk.ImageCopy2{.{
        .src_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 },
        .src_offset = .{ .x = 0, .y = 0, .z = 0 },
        .dst_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = work.level, .base_array_layer = face, .layer_count = 1 },
        .dst_offset = .{ .x = 0, .y = 0, .z = 0 },
        .extent = .{ .width = size, .height = size, .depth = 1 },
    }};
    r.vkd.cmdCopyImage2(r.command_buffer, &.{
        .src_image = from.handle,
        .src_image_layout = .transfer_src_optimal,
        .dst_image = cube.image,
        .dst_image_layout = .transfer_dst_optimal,
        .region_count = regions.len,
        .p_regions = &regions,
    });
    if (work.fill_smaller_levels) {
        var level = work.level + 1;
        while (level < all_levels) : (level += 1) recordHalving(r, cube.image, cube.size, face, level);
        // The halved-from levels are back in the transfer-destination layout of the rest.
        const halved = all_levels - 1 - work.level;
        if (halved > 0) barrier.transition(r.vkd, r.command_buffer, cube.image, .{
            .src_stage_mask = .{ .all_transfer = true },
            .dst_stage_mask = .{ .all_transfer = true },
            .old_layout = .transfer_src_optimal,
            .new_layout = .transfer_dst_optimal,
            .base_level = work.level,
            .level_count = halved,
            .base_layer = face,
        });
    }
    barrier.transition(r.vkd, r.command_buffer, cube.image, .{
        .src_stage_mask = .{ .all_transfer = true },
        .src_access_mask = .{ .transfer_write = true },
        .dst_stage_mask = .{ .fragment_shader = true },
        .dst_access_mask = .{ .shader_sampled_read = true },
        .old_layout = .transfer_dst_optimal,
        .new_layout = .read_only_optimal,
        .level_count = all_levels,
        .layer_count = 6,
    });
    cube.written.* = true;
    r.timers.mark(r.vkd, r.command_buffer, pass.label, "");
}

/// Copies a target into an image outside the renderer, which gets and gives
/// it back in the colour attachment layout.
fn recordShow(recorder: *FrameRecorder, r: Recording, group: frame_plan.Group, into: HostImage) void {
    const pass = &r.frame.passes.items[group.first];
    const source = pass.reads[0];
    const from = recorder.targets.get(recorder.plan.imageOf(source).?);
    if (!std.meta.eql(from.desc.size, into.size)) return recorder.warnBadKeep(pass.label, "the target is not the size of the image it goes to");
    recorder.useTarget(source, .copy_from, false);
    recorder.barriers.flush(r.vkd, r.command_buffer);
    const image: vk.Image = @fromBackingInt(into.handle);
    barrier.transition(r.vkd, r.command_buffer, image, .{
        .src_stage_mask = .{ .all_commands = true },
        .dst_stage_mask = .{ .all_transfer = true },
        .dst_access_mask = .{ .transfer_write = true },
        .old_layout = .undefined,
        .new_layout = .transfer_dst_optimal,
        .base_layer = into.layer,
    });
    const regions = [_]vk.ImageCopy2{.{
        .src_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 },
        .src_offset = .{ .x = 0, .y = 0, .z = 0 },
        .dst_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = into.layer, .layer_count = 1 },
        .dst_offset = .{ .x = 0, .y = 0, .z = 0 },
        .extent = .{ .width = into.size.width, .height = into.size.height, .depth = 1 },
    }};
    r.vkd.cmdCopyImage2(r.command_buffer, &.{
        .src_image = from.handle,
        .src_image_layout = .transfer_src_optimal,
        .dst_image = image,
        .dst_image_layout = .transfer_dst_optimal,
        .region_count = regions.len,
        .p_regions = &regions,
    });
    barrier.transition(r.vkd, r.command_buffer, image, .{
        .src_stage_mask = .{ .all_transfer = true },
        .src_access_mask = .{ .transfer_write = true },
        .dst_stage_mask = .{ .color_attachment_output = true },
        .dst_access_mask = .{ .color_attachment_read = true },
        .old_layout = .transfer_dst_optimal,
        .new_layout = .color_attachment_optimal,
        .base_layer = into.layer,
    });
    r.timers.mark(r.vkd, r.command_buffer, pass.label, "");
}

/// Blits level `level - 1` of a cube's `face` down into `level`, leaving the
/// source in the transfer-source layout.
fn recordHalving(r: Recording, image: vk.Image, size: u32, face: u32, level: u32) void {
    barrier.transition(r.vkd, r.command_buffer, image, .{
        .src_stage_mask = .{ .all_transfer = true },
        .src_access_mask = .{ .transfer_write = true },
        .dst_stage_mask = .{ .all_transfer = true },
        .dst_access_mask = .{ .transfer_read = true },
        .old_layout = .transfer_dst_optimal,
        .new_layout = .transfer_src_optimal,
        .base_level = level - 1,
        .base_layer = face,
    });
    const larger: i32 = @intCast(Texture.levelSize(size, level - 1));
    const smaller: i32 = @intCast(Texture.levelSize(size, level));
    const regions = [_]vk.ImageBlit2{.{
        .src_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = level - 1, .base_array_layer = face, .layer_count = 1 },
        .src_offsets = .{ .{ .x = 0, .y = 0, .z = 0 }, .{ .x = larger, .y = larger, .z = 1 } },
        .dst_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = level, .base_array_layer = face, .layer_count = 1 },
        .dst_offsets = .{ .{ .x = 0, .y = 0, .z = 0 }, .{ .x = smaller, .y = smaller, .z = 1 } },
    }};
    r.vkd.cmdBlitImage2(r.command_buffer, &.{
        .src_image = image,
        .src_image_layout = .transfer_src_optimal,
        .dst_image = image,
        .dst_image_layout = .transfer_dst_optimal,
        .region_count = regions.len,
        .p_regions = &regions,
        .filter = .linear,
    });
}

fn warnBadKeep(recorder: *FrameRecorder, label: []const u8, why: []const u8) void {
    if (recorder.warned_bad_keep) return;
    log.warn(.render, "{s}: not copied, as {s} (logged once)", .{ label, why });
    recorder.warned_bad_keep = true;
}

/// Copies the screen's own image to its place in the window, over black bars.
fn recordBlit(recorder: *FrameRecorder, r: Recording) void {
    const vkd = r.vkd;
    const screen = recorder.targets.get(recorder.plan.imageOf(.screen).?);
    recorder.useTarget(.screen, .copy_from, false);
    recorder.useWindow(r, .copy_to, true);
    if (r.view.placement.hasBars(r.view.window)) {
        vkd.cmdClearColorImage(r.command_buffer, r.window.?.image, .transfer_dst_optimal, &.{ .float_32 = bar_color }, &.{.{
            .aspect_mask = .{ .color = true },
            .base_mip_level = 0,
            .level_count = 1,
            .base_array_layer = 0,
            .layer_count = 1,
        }});
        recorder.useWindow(r, .copy_to, false);
    }
    const layers: vk.ImageSubresourceLayers = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 };
    const regions = [_]vk.ImageBlit2{.{
        .src_subresource = layers,
        .src_offsets = corners(if (r.view.scaled) r.view.placement.src else .full(screen.desc.size)),
        .dst_subresource = layers,
        .dst_offsets = corners(r.view.placement.dst),
    }};
    vkd.cmdBlitImage2(r.command_buffer, &.{
        .src_image = screen.handle,
        .src_image_layout = .transfer_src_optimal,
        .dst_image = r.window.?.image,
        .dst_image_layout = .transfer_dst_optimal,
        .region_count = regions.len,
        .p_regions = &regions,
        .filter = if (r.view.scaled) r.window.?.filter else .nearest,
    });
    r.timers.mark(vkd, r.command_buffer, "scaling", "");
}

fn clearWindow(recorder: *FrameRecorder, r: Recording) void {
    recorder.useWindow(r, .color, true);
    const color: Surface = .{
        .image = r.window.?.image,
        .view = r.window.?.view,
        .extent = r.window.?.extent,
        .format = recorder.screen_format,
        .state = &recorder.window_state,
        .layout = .{ .content = r.view.content, .placement = r.view.placement },
    };
    beginRendering(r, color, r.frame.clear_color, null, .{
        .first = 0,
        .count = 0,
        .color = .screen,
        .depth = null,
        .color_load = .clear,
        .depth_load = .dont_care,
        .color_store = true,
        .depth_store = false,
        .copy = false,
    }, null);
    r.vkd.cmdEndRendering(r.command_buffer);
}

fn useTarget(recorder: *FrameRecorder, target: Target, to: State, discard: bool) void {
    const image = recorder.targets.get(recorder.plan.imageOf(target).?);
    recorder.barriers.use(image.handle, &image.state, image.aspect(), to, discard);
}

fn useWindow(recorder: *FrameRecorder, r: Recording, to: State, discard: bool) void {
    recorder.barriers.use(r.window.?.image, &recorder.window_state, .{ .color = true }, to, discard);
    recorder.barriers.flush(r.vkd, r.command_buffer);
}

/// Image barriers recorded together.
const BarrierBatch = struct {
    barriers: [max]vk.ImageMemoryBarrier2 = undefined,
    count: u32 = 0,

    /// Two attachments and every read of every pass in a frame fit.
    const max = 2 + Frame.targets_max;

    /// Makes `image`, in `state`, ready for `to`; `discard` drops its contents.
    fn use(batch: *BarrierBatch, image: vk.Image, state: *State, aspect: vk.ImageAspectFlags, to: State, discard: bool) void {
        const between = Targets.barrierBetween(state.*, to, discard) orelse {
            state.* = Targets.joined(state.*, to);
            return;
        };
        batch.barriers[batch.count] = barrier.image(image, .{
            .src_stage_mask = between.src.stage,
            .src_access_mask = between.src.access,
            .dst_stage_mask = between.dst.stage,
            .dst_access_mask = between.dst.access,
            .old_layout = between.src.layout,
            .new_layout = between.dst.layout,
            .aspect = aspect,
        });
        batch.count += 1;
        state.* = to;
    }

    fn flush(batch: *BarrierBatch, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
        if (batch.count == 0) return;
        vkd.cmdPipelineBarrier2(command_buffer, &.{
            .image_memory_barrier_count = batch.count,
            .p_image_memory_barriers = &batch.barriers,
        });
        batch.count = 0;
    }
};

fn beginRendering(r: Recording, color: Surface, clear_color: DrawList.Color, depth: ?Surface, group: frame_plan.Group, shading_rates: ?*const vk.RenderingFragmentShadingRateAttachmentInfoKHR) void {
    const depth_attachment: vk.RenderingAttachmentInfo = if (depth) |surface_| .{
        .image_view = surface_.view,
        .image_layout = .depth_attachment_optimal,
        .resolve_mode = .{},
        .resolve_image_layout = .undefined,
        .load_op = loadOp(group.depth_load),
        .store_op = if (group.depth_store) .store else .dont_care,
        .clear_value = .{ .depth_stencil = .{ .depth = depth_buffer.clear_depth, .stencil = 0 } },
    } else undefined;
    const color_attachments = [_]vk.RenderingAttachmentInfo{.{
        .image_view = color.view,
        .image_layout = .color_attachment_optimal,
        .resolve_mode = .{},
        .resolve_image_layout = .undefined,
        .load_op = loadOp(group.color_load),
        .store_op = if (group.color_store) .store else .dont_care,
        .clear_value = .{ .color = .{ .float_32 = clear_color } },
    }};
    r.vkd.cmdBeginRendering(r.command_buffer, &.{
        .p_next = shading_rates,
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = color.extent },
        .layer_count = 1,
        .view_mask = 0,
        .color_attachment_count = color_attachments.len,
        .p_color_attachments = &color_attachments,
        .p_depth_attachment = if (depth == null) null else &depth_attachment,
    });
}

fn loadOp(load: frame_plan.Load) vk.AttachmentLoadOp {
    return switch (load) {
        .clear => .clear,
        .load => .load,
        .dont_care => .dont_care,
    };
}

/// `area` of `dst` in whole pixels, at least one.
fn areaPixels(dst: scaling.Rect, area: ?Frame.Area) vk.Rect2D {
    const part = area orelse return rect2d(dst);
    const left = fraction(dst.width, part.x);
    const top = fraction(dst.height, part.y);
    const right = fraction(dst.width, part.x + part.width);
    const bottom = fraction(dst.height, part.y + part.height);
    const x = @min(left, dst.width - 1);
    const y = @min(top, dst.height - 1);
    return .{
        .offset = .{ .x = @intCast(dst.x + x), .y = @intCast(dst.y + y) },
        .extent = .{ .width = @max(right, x + 1) - x, .height = @max(bottom, y + 1) - y },
    };
}

fn fraction(pixels: u32, part: f32) u32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(pixels)) * part));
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

/// The descriptor slot for `texture` (`Batcher2d.append` calls it), falling
/// back to white (logged once) for a texture that was destroyed while a draw
/// list still held it.
pub fn textureIndex(recorder: *FrameRecorder, texture: ?Texture) u32 {
    return recorder.gpu.textures.descriptorIndex(texture) orelse {
        if (!recorder.warned_stale_texture) {
            log.warn(.render, "a draw list used destroyed texture {f}; drawing it white (logged once)", .{texture.?.handle});
            recorder.warned_stale_texture = true;
        }
        return recorder.gpu.textures.descriptorIndex(null).?;
    };
}

const testing = std.testing;

test "an area becomes whole pixels of the target, never none, neighbours meeting" {
    const dst: scaling.Rect = .{ .x = 100, .y = 10, .width = 801, .height = 601 };
    const left = areaPixels(dst, .{ .width = 0.5 });
    const right = areaPixels(dst, .{ .x = 0.5, .width = 0.5 });
    try testing.expectEqual(@as(i32, @intCast(left.extent.width)) + left.offset.x, right.offset.x);
    try testing.expectEqual(dst.width, left.extent.width + right.extent.width);
    const sliver = areaPixels(dst, .{ .x = 0.9999, .width = 0.0001 });
    try testing.expectEqual(1, sliver.extent.width);
    try testing.expectEqual(900, sliver.offset.x);
    try testing.expectEqual(rect2d(dst), areaPixels(dst, null));
}
