//! Draws 3D scenes: the world, meshes, and skinned meshes of a draw list as
//! one camera sees them, then its transparent surfaces and sprites far to near.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const DrawList = @import("../DrawList.zig");
const Overlay = @import("../Overlay.zig");
const DynamicLights = @import("../DynamicLights.zig");
const Frame = @import("../Frame.zig");
const Frustum = @import("../Frustum.zig");
const Material = @import("../Material.zig");
const frame_plan = @import("../frame_plan.zig");
const scaling = @import("../scaling.zig");
const depth = @import("depth.zig");
const FrameArena = @import("FrameArena.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuTimers = @import("GpuTimers.zig");
const GroundFogPass = @import("GroundFogPass.zig");
const GroundFogSim = @import("GroundFogSim.zig");
const HiddenPass = @import("HiddenPass.zig");
const LooseGroundPass = @import("LooseGroundPass.zig");
const LooseGroundSim = @import("LooseGroundSim.zig");
const MeshPass = @import("MeshPass.zig");
const Meshes = @import("Meshes.zig");
const MeshParts = @import("MeshParts.zig");
const ParticlePass = @import("ParticlePass.zig");
const ParticleView = @import("ParticleView.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PixelRect = @import("PixelRect.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const ReflectionProbeList = @import("ReflectionProbeList.zig");
const ReflectionRays = @import("ReflectionRays.zig");
const scene_constants = @import("scene_constants.zig");
const SceneRendering = @import("SceneRendering.zig");
const LayerTables = @import("LayerTables.zig");
const Shaders = @import("Shaders.zig");
const SkinnedPass = @import("SkinnedPass.zig");
const SkyPass = @import("SkyPass.zig");
const SpritePass = @import("SpritePass.zig");
const SubsurfacePass = @import("SubsurfacePass.zig");
const LightShadowPass = @import("LightShadowPass.zig");
const SunShadowPass = @import("SunShadowPass.zig");
const SurfaceDrawing = @import("SurfaceDrawing.zig");
const Textures = @import("Textures.zig");
const TransparentPass = @import("TransparentPass.zig");
const GlassPass = @import("GlassPass.zig");
const WorldPass = @import("WorldPass.zig");

const log = core.log;
const Mat4 = core.math.Mat4;

/// Owns the passes; free with `deinit` once the GPU is done with them. Main thread only.
pub const ScenePasses = @This();

pub const Error = TransparentPass.Error || ParticleView.Error || ReflectionRays.Error || SubsurfacePass.Error || GroundFogPass.Error || HiddenPass.Error;

/// A draw list as one camera sees it, its data in the frame's memory.
pub const Scene = struct {
    list: *const DrawList,
    camera: DrawList.Camera,
    aspect: f32,
    brightness: f32,
    light: Frame.SceneLight,
    /// Whether it reads suns' shadow maps.
    has_sun_shadows: bool,
    /// Whether it has moving things for surfaces to mirror.
    has_traced: bool,
    /// Whether what blends is seen through its ground fog.
    fogs_blended: bool,
    /// Which passes have something scattering light inside.
    scattering: Scattering,
    /// The scene constants.
    constants: vk.DeviceAddress,
    /// The mesh draws' data, from `MeshPass.prepare`.
    draws: vk.DeviceAddress,
    skinned: SkinnedPass.Prepared,
    sprites: SpritePass.Prepared,
    transparent: TransparentPass.Prepared,
    /// Of `ParticleView.scenes`; null when it shows none.
    particles: ?u32 = null,
    /// Null when it shows none.
    ground_fog: ?GroundFogPass.Prepared,
    /// Null when it shows none.
    loose_ground: ?LooseGroundPass.Prepared,
    frustum: Frustum,
    view_projection: Mat4,
    projection: DynamicLights.Projection,

    /// The world-space box of `piece`; null when its mesh was destroyed.
    fn boxOf(scene: *const Scene, piece: SubsurfacePass.Piece, meshes: *const Meshes) ?core.math.Aabb {
        const list = scene.list;
        switch (piece.pass) {
            .world => return list.world.?.surfaces[piece.index].bounds,
            .mesh => {
                const draw = list.meshes.items[piece.index];
                return (meshes.boundsOf(draw.mesh) orelse return null).placed(draw.transform);
            },
            .skinned => {
                const skinned = list.skinned.items[piece.index];
                const joints = list.joints.items[skinned.first_joint..][0..skinned.joint_count];
                return (meshes.boundsOf(skinned.draw.mesh) orelse return null).posed(skinned.draw.transform, joints);
            },
        }
    }
};

/// Which of a draw list's things have materials that scatter light inside
/// and are drawn so (`Material.scattersInside`).
const Scattering = struct {
    world: bool = false,
    meshes: bool = false,
    skinned: bool = false,

    fn any(scattering: Scattering) bool {
        return scattering.world or scattering.meshes or scattering.skinned;
    }

    /// Sets `transparent_too` if a transparent material asks for it in vain.
    fn of(list: *const DrawList, transparent_too: *bool) Scattering {
        var found: Scattering = .{};
        if (list.world) |world| {
            for (world.surfaces) |surface| found.world = scatters(surface.material, transparent_too) or found.world;
        }
        for (list.meshes.items) |draw| for (draw.parts orelse &.{}) |part| {
            found.meshes = scatters(part.material, transparent_too) or found.meshes;
        };
        for (list.skinned.items) |skinned| for (skinned.draw.parts orelse &.{}) |part| {
            found.skinned = scatters(part.material, transparent_too) or found.skinned;
        };
        return found;
    }

    fn scatters(material: *const Material, transparent_too: *bool) bool {
        if (!material.scattersInside()) return false;
        if (!material.isTransparent()) return true;
        transparent_too.* = true;
        return false;
    }
};

/// Every pass's pipelines for one kind of target.
const Pipelines = struct {
    world: WorldPass.Pipelines,
    mesh: MeshParts.Pipelines,
    skinned: MeshParts.Pipelines,
    sprites: SpritePass.Pair,
};

gpa: std.mem.Allocator,
mesh_pass: MeshPass = .{},
skinned_pass: SkinnedPass = .{},
sprite_pass: SpritePass = .{},
world_pass: WorldPass = .{},
particle_pass: ParticlePass = .{},
transparent_pass: TransparentPass = .{},
subsurface: SubsurfacePass,
ground_fog_pass: GroundFogPass = .{},
loose_ground_pass: LooseGroundPass = .{},
hidden_pass: HiddenPass,
dynamic_lights: DynamicLights,
reflection_probes: ReflectionProbeList,
layer_tables: LayerTables.Addresses,
/// The most dynamic lights drawn at once; see `Renderer.setDynamicLightsMax`.
dynamic_lights_max: u32 = DynamicLights.lights_max,
/// See `Renderer.setReliefShadows`.
relief_shadows: bool = true,
/// The frame's scenes, so one drawn in several passes is prepared once.
scenes: std.ArrayList(Scene) = .empty,
/// Drawn behind every scene and lighting it; null for none.
sky: ?*SkyPass = null,
/// The frame's shadows of the sky's suns; null for none.
sun_shadows: ?*const SunShadowPass = null,
/// The frame's shadows of dynamic lights; null for none.
light_shadows: ?*const LightShadowPass = null,
/// Orders the frame's particles; null when none are shown.
particle_view: ?*ParticleView = null,
/// Traces what the frame's shiny surfaces mirror; null traces nothing.
rays: ?*ReflectionRays = null,
/// The frame's ground fogs; null shows none.
ground_fog: ?*const GroundFogSim = null,
/// The frame's loose ground; null shows none.
loose_ground: ?*LooseGroundSim = null,
warned_transparent_scattering: bool = false,
/// Set once logged, so a bad list does not flood the log.
warned_stale_overlay: bool = false,

/// `layer_tables` are read by every scene's layered materials.
pub fn init(gpa: std.mem.Allocator, layer_tables: LayerTables.Addresses) std.mem.Allocator.Error!ScenePasses {
    return .{ .gpa = gpa, .subsurface = .init(gpa), .hidden_pass = .init(gpa), .dynamic_lights = try .init(gpa), .reflection_probes = .init(gpa), .layer_tables = layer_tables };
}

pub fn deinit(passes: *ScenePasses, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder) void {
    passes.mesh_pass.deinit(builder);
    passes.skinned_pass.deinit(builder);
    passes.sprite_pass.deinit(builder);
    passes.world_pass.deinit(builder);
    passes.particle_pass.deinit(builder);
    passes.transparent_pass.deinit(passes.gpa);
    passes.subsurface.deinit(context, allocator, builder);
    passes.ground_fog_pass.deinit(context, allocator, builder);
    passes.loose_ground_pass.deinit(passes.gpa, context, allocator);
    passes.hidden_pass.deinit(context, allocator);
    passes.dynamic_lights.deinit();
    passes.reflection_probes.deinit();
    passes.scenes.deinit(passes.gpa);
}

/// Forgets the last frame's scenes.
pub fn reset(passes: *ScenePasses) void {
    passes.scenes.clearRetainingCapacity();
    passes.transparent_pass.reset();
    passes.subsurface.pieces.clearRetainingCapacity();
}

/// The index in `scenes` of `list` seen from `camera`, scaled by
/// `brightness`, and lit by `light`, written for this frame if it was not yet.
pub fn prepare(passes: *ScenePasses, context: *const Context, allocator: *GpuAllocator, arena: *FrameArena, meshes: *const Meshes, textures: *const Textures, list: *const DrawList, camera: DrawList.Camera, content: scaling.Size, brightness: f32, light: Frame.SceneLight, submitted: u64) (FrameArena.Error || ReflectionRays.Error)!u32 {
    const aspect = @as(f32, @floatFromInt(content.width)) / @as(f32, @floatFromInt(content.height));
    for (passes.scenes.items, 0..) |*scene, i| {
        if (scene.list == list and scene.aspect == aspect and scene.brightness == brightness and scene.light == light and std.meta.eql(scene.camera, camera)) return @intCast(i);
    }
    const projection: Mat4 = .perspective(camera.fov_y, aspect, camera.near);
    const view_projection = camera.view.mul(projection);
    const frustum: Frustum = .fromViewProjection(view_projection);
    const dynamic = light == .all;
    const reflected = light != .baked;
    const light_shadows: LightShadowPass.ForScene = if (passes.light_shadows) |shadows| shadows.forScene(list, light) else .{};
    try passes.dynamic_lights.build(if (dynamic) list.lights.items else &.{}, light_shadows.casts, camera.view, .fromPerspective(projection), passes.dynamic_lights_max);
    try passes.reflection_probes.build(if (reflected) list.reflection_probes else &.{}, textures, frustum);
    const clouds: []const core.math.Aabb = if (passes.particle_view) |view| (if (list.particles) view.cloudsNow() else &.{}) else &.{};
    const transparent = try passes.transparent_pass.prepare(passes.gpa, list, clouds, camera.view, view_projection, frustum, DynamicLights.Projection.fromPerspective(projection).scale_y);
    const sun_shadows: SunShadowPass.ForScene = if (passes.sun_shadows) |shadows| shadows.forScene(list, light) else .{};
    // Another eye sees the same things, so they are written once.
    const same = passes.find(list);
    const draws = if (same) |scene| scene.draws else try MeshPass.prepare(arena, list);
    const skinned = if (same) |scene| scene.skinned else try SkinnedPass.prepare(arena, list);
    const traced: vk.DeviceAddress = if (passes.rays) |rays| (if (light == .all) try rays.prepareScene(context, allocator, arena, meshes, textures, .{
        .list = list,
        .draws = draws,
        .skinned = skinned,
        .frustum = frustum,
        .eye = eyeOf(camera.view),
        .probes = passes.reflection_probes.probes.items,
        .lights = if (passes.dynamic_lights_max == 0) &.{} else list.lights.items,
        .casts = light_shadows.casts,
    }, submitted) else 0) else 0;
    const sky_light = if (passes.sky) |sky| sky.lightAddress() else 0;
    const ground_fog = if (light == .all) try passes.ground_fog_pass.prepare(arena, if (list.ground_fog) passes.ground_fog else null, list.haze, textures, sky_light, frustum, brightness) else null;
    const fogs: []const u8 = if (ground_fog) |*fog| (if (passes.ground_fog_pass.draws) std.mem.asBytes(&fog.constants) else &.{}) else &.{};
    const loose_ground = if (passes.loose_ground) |sim| (if (list.loose_ground != null and light == .all) try passes.loose_ground_pass.prepare(passes.gpa, arena, sim, list.loose_ground.?.tunnels, frustum, eyeOf(camera.view)) else null) else null;
    try passes.scenes.append(passes.gpa, .{
        .list = list,
        .camera = camera,
        .aspect = aspect,
        .brightness = brightness,
        .light = light,
        .has_sun_shadows = sun_shadows.address != 0,
        .has_traced = traced != 0,
        .fogs_blended = fogs.len != 0,
        .scattering = passes.scatteringOf(list),
        .constants = try scene_constants.write(arena, camera.view, projection, &passes.dynamic_lights, passes.reflection_probes.probes.items, passes.layer_tables, sky_light, sun_shadows, light_shadows, traced, try passes.overlaysFor(arena, textures, list), fogs, brightness, @floatCast(list.time_seconds)),
        .draws = draws,
        .skinned = skinned,
        .sprites = try passes.sprite_pass.prepare(arena, textures, list.sprites.items, passes.transparent_pass.order(transparent)),
        .transparent = transparent,
        .ground_fog = ground_fog,
        .loose_ground = loose_ground,
        .view_projection = view_projection,
        .frustum = frustum,
        .projection = .fromPerspective(projection),
    });
    return @intCast(passes.scenes.items.len - 1);
}

fn eyeOf(view: Mat4) core.math.Vec3 {
    const at = scene_constants.cameraPosition(view);
    return .{ .x = at[0], .y = at[1], .z = at[2] };
}

fn scatteringOf(passes: *ScenePasses, list: *const DrawList) Scattering {
    var transparent_too = false;
    const found: Scattering = .of(list, &transparent_too);
    if (transparent_too and !passes.warned_transparent_scattering) {
        core.log.warn(.render, "a transparent material has a subsurface, which only opaque ones are drawn with; drawing without it (logged once)", .{});
        passes.warned_transparent_scattering = true;
    }
    return found;
}

/// A prepared scene drawing `list`, whichever camera sees it; null for none.
pub fn find(passes: *const ScenePasses, list: *const DrawList) ?*const Scene {
    for (passes.scenes.items) |*scene| if (scene.list == list) return scene;
    return null;
}

/// Readies the particles of scene `index`, unless they are already or it can
/// see none, to cross its groups if those are `peeled` where it is drawn.
pub fn prepareParticles(passes: *ScenePasses, context: *const Context, allocator: *GpuAllocator, arena: *FrameArena, index: u32, peeled: bool, submitted: u64) ParticleView.Error!void {
    const view = passes.particle_view orelse return;
    const scene = &passes.scenes.items[index];
    if (scene.particles != null) return;
    const items = passes.transparent_pass.order(scene.transparent);
    const groups = if (peeled) passes.transparent_pass.groupsOf(scene.transparent) else &.{};
    scene.particles = try view.prepare(context, allocator, arena, scene.list, items, groups, scene.camera.view, scene.view_projection, scene.frustum, submitted);
}

/// Whether recording scene `index` may pause its drawing (`SceneRendering`),
/// which then has to store the depth.
pub fn mayPause(passes: *const ScenePasses, index: u32) bool {
    const scene = &passes.scenes.items[index];
    const apart = passes.subsurface.settings.drawsApart() and scene.light == .all and scene.scattering.any();
    return apart or scene.ground_fog != null or scene.particles != null or passes.transparent_pass.mayPause(scene.transparent);
}

/// What draws the depth of scene `index`'s world alone into one like `format`; null when nothing would be left out for
/// it, or until that is compiled in the background.
pub fn hiderFor(passes: *ScenePasses, builder: PipelineVariants.Builder, index: u32, parts: Frame.Parts, format: vk.Format, textures: *const Textures) Error!?Pipeline {
    const scene = &passes.scenes.items[index];
    if (!parts.world or scene.list.world == null or scene.loose_ground == null) return null;
    const pipeline = try passes.world_pass.depthPipeline(builder, format);
    return if (try passes.hidden_pass.isReady(builder, textures)) pipeline else null;
}

/// Draws the depth of scene `index`'s world with what `hiderFor` gave, into a rendering of that alone.
pub fn recordHider(passes: *ScenePasses, pipeline: Pipeline, index: u32, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, meshes: *const Meshes, textures: *const Textures, layout: frame_plan.Layout) void {
    const scene = &passes.scenes.items[index];
    passes.world_pass.recordDepth(pipeline, vkd, command_buffer, meshes, textures, scene.list.world.?, scene.constants, scene.frustum, depth.layerViewport(contentViewport(layout), .scene), rect2d(layout.placement.dst));
}

/// Has `record` leave out what of scene `index` lies behind what `recordHider` drew, which is at `depth_slot` among the
/// bindless textures, ready for compute shaders to read.
pub fn leaveOutHidden(passes: *ScenePasses, index: u32, r: HiddenPass.Recording, depth_slot: u32, extent: vk.Extent2D, layout: frame_plan.Layout) Error!void {
    const scene = &passes.scenes.items[index];
    const ground = &scene.loose_ground.?;
    ground.place = try passes.hidden_pass.record(r, .{
        .depth = depth_slot,
        .extent = extent,
        .view_projection = scene.view_projection,
        .viewport = depth.layerViewport(contentViewport(layout), .scene),
    }, ground.asked);
}

/// What `record` draws with and into.
pub const Recording = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    shaders: *Shaders,
    arena: *FrameArena,
    timers: *GpuTimers,
    layout: frame_plan.Layout,
    parts: Frame.Parts,
    label: []const u8,
    /// Ready for this scene when glass can read what is behind it.
    glass: *GlassPass,
    /// The targets, which surfaces scattering light inside pause the drawing
    /// into; null when they are not both a colour and a depth.
    rendering: ?SceneRendering,
    gpu: GlassPass.Gpu,
    /// Of the colour target.
    extent: vk.Extent2D,
};

/// Records scene `index` of `scenes` into targets like `key`.
pub fn record(passes: *ScenePasses, builder: PipelineVariants.Builder, key: PipelineVariants.Key, index: u32, r: Recording) Error!void {
    const scene = &passes.scenes.items[index];
    // Relief shades only live lights, which captures of baked light have none of.
    const shades_relief = passes.relief_shadows and scene.light == .all;
    const lit_key = key.litBySuns(scene.has_sun_shadows).tracing(scene.has_traced).shadingRelief(shades_relief).inGroundFog(scene.fogs_blended);
    const apart = try passes.subsurfacesApart(builder, key, scene, r);
    const subsurface = subsurfaceNeed(key, scene, if (apart) |a| a.blur != null else false);
    const pipelines = try passes.pipelinesFor(builder, key, lit_key, .{
        .world = if (scene.scattering.world and r.parts.world) subsurface else .{},
        .meshes = if (scene.scattering.meshes and (r.parts.meshes or r.parts.held)) subsurface else .{},
        .skinned = if (scene.scattering.skinned and (r.parts.meshes or r.parts.held)) subsurface else .{},
    });
    const particles: ?ParticlePass.Drawing = if (scene.particles) |of| try passes.particle_pass.drawingOf(builder, key, passes.particle_view.?.ordered(of)) else null;
    const surfaces: SurfaceDrawing = .{ .shaders = r.shaders, .builder = builder, .arena = r.arena, .textures = r.textures, .key = lit_key, .subsurface = subsurface, .apart = if (apart != null) &passes.subsurface else null, .overlays = drawnOverlays(r.shaders, scene.list), .roughness_max = pipelines.world.roughness_max };
    const scissor = rect2d(r.layout.placement.dst);
    const viewport = contentViewport(r.layout);
    const scene_viewport = depth.layerViewport(viewport, .scene);
    if (r.parts.world) {
        // First, as what it covers is then not shaded.
        if (scene.list.loose_ground) |*draw| if (scene.loose_ground == null and scene.light == .all) {
            try passes.loose_ground_pass.warmUp(surfaces, draw, passes.loose_ground.?.state.shades);
        };
        if (scene.loose_ground) |*prepared| {
            r.vkd.cmdSetViewport(r.command_buffer, 0, &.{scene_viewport});
            r.vkd.cmdSetScissor(r.command_buffer, 0, &.{scissor});
            try passes.loose_ground_pass.record(passes.loose_ground.?, surfaces, r.vkd, r.command_buffer, r.textures, prepared, &scene.list.loose_ground.?, passes.loose_ground.?.state.shades, scene.constants);
            r.timers.mark(r.vkd, r.command_buffer, "loose_ground", "draw");
        }
        if (scene.list.world) |world| {
            try passes.world_pass.record(pipelines.world, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, world, scene.constants, scene.frustum, eyeOf(scene.camera.view), scene_viewport, scissor);
        }
        r.timers.mark(r.vkd, r.command_buffer, r.label, "world");
    }
    var scene_parts = r.parts;
    scene_parts.held = false;
    try passes.recordSolids(pipelines, surfaces, scene, scene_parts, viewport, scissor, r);
    if (apart) |a| try passes.recordSubsurface(a, pipelines, surfaces, scene, .scene, viewport, scissor, r);
    if (r.parts.world) try passes.recordSky(builder, key, scene, scene_viewport, scissor, r);
    if (r.parts.world) try passes.recordGroundFog(builder, scene, scene_viewport, scissor, r);
    try passes.recordAmongParticles(pipelines, surfaces, scene, particles, viewport, scissor, r);
    if (r.parts.held) {
        try passes.recordSolids(pipelines, surfaces, scene, .only_held, viewport, scissor, r);
        if (apart) |a| try passes.recordSubsurface(a, pipelines, surfaces, scene, .held, viewport, scissor, r);
        r.glass.drewSolids();
        try passes.recordTransparent(pipelines, surfaces, scene, null, .held, viewport, scissor, r);
    }
}

/// What `scene`'s surfaces scattering light inside are drawn with, apart from
/// its other solids; null when they are drawn among them. Without the blur
/// until that is compiled.
fn subsurfacesApart(passes: *ScenePasses, builder: PipelineVariants.Builder, key: PipelineVariants.Key, scene: *const Scene, r: Recording) Error!?SubsurfacePass.Recording {
    const settings = passes.subsurface.settings;
    if (!settings.drawsApart() or !scene.scattering.any() or scene.light != .all) return null;
    const rendering = r.rendering orelse return null;
    const blur = if (settings.blur) try passes.subsurface.blur.pipelinesFor(builder, key) else null;
    if (blur == null and !settings.transmission) return null;
    passes.subsurface.side = if (blur != null) .front_split else .front;
    return .{
        .vkd = r.vkd,
        .command_buffer = r.command_buffer,
        .context = r.gpu.context,
        .allocator = r.gpu.allocator,
        .textures = r.textures,
        .submitted = r.gpu.submitted,
        .rendering = rendering,
        .blur = blur,
    };
}

/// What the overlays of `list` read, for `scene_constants.write`.
fn overlaysFor(passes: *ScenePasses, arena: *FrameArena, textures: *const Textures, list: *const DrawList) FrameArena.Error!vk.DeviceAddress {
    var stale = false;
    const address = try SurfaceDrawing.writeOverlays(arena, textures, list.overlays, &stale);
    if (stale and !passes.warned_stale_overlay) {
        log.warn(.render, "an overlay used a destroyed texture; drawing without it (logged once)", .{});
        passes.warned_stale_overlay = true;
    }
    return address;
}

/// The overlays of `list` that can be drawn: those it has data for, once the game has given their shaders.
fn drawnOverlays(shaders: *const Shaders, list: *const DrawList) Overlay.Set {
    var drawn: Overlay.Set = .empty;
    if (shaders.overlaid != null) drawn.setRangeValue(.{ .start = 0, .end = @min(list.overlays.len, Overlay.max) }, true);
    return drawn;
}

fn subsurfaceNeed(key: PipelineVariants.Key, scene: *const Scene, spread: bool) PipelineVariants.SubsurfaceNeed {
    if (key.isMask()) return .{};
    // Reflection captures are drawn once, so theirs cannot come later.
    if (scene.light != .all) return .{ .joined = .now };
    return .{ .joined = .soon, .split = if (spread) .soon else .not };
}

/// Draws what the solids of `layer` left for `SubsurfacePass`.
fn recordSubsurface(passes: *ScenePasses, apart: SubsurfacePass.Recording, pipelines: Pipelines, surfaces: SurfaceDrawing, scene: *const Scene, layer: DrawList.Layer, viewport: vk.Viewport, scissor: vk.Rect2D, r: Recording) Error!void {
    const pieces = &passes.subsurface.pieces;
    defer pieces.clearRetainingCapacity();
    const layer_viewport = depth.layerViewport(viewport, layer);
    var area: PixelRect = .empty;
    var seen: usize = 0;
    for (pieces.items) |piece| {
        const box = scene.boxOf(piece, r.meshes) orelse continue;
        const covered = SubsurfacePass.areaOf(box, scene.frustum, scene.view_projection, layer_viewport, r.extent);
        if (covered.isEmpty()) continue;
        area = area.merged(covered);
        pieces.items[seen] = piece;
        seen += 1;
    }
    if (seen == 0) return;

    const set = try passes.subsurface.pause(apart);
    r.vkd.cmdSetViewport(r.command_buffer, 0, &.{layer_viewport});
    r.vkd.cmdSetScissor(r.command_buffer, 0, &.{scissor});
    var fronts = surfaces;
    if (passes.subsurface.settings.transmission) {
        SubsurfacePass.beginBack(apart, set, area);
        try passes.recordPieces(pieces.items[0..seen], .glass_back, pipelines, surfaces, scene, r);
        fronts.glass = SubsurfacePass.endBack(apart, set, area, layer);
        r.timers.mark(r.vkd, r.command_buffer, r.label, "subsurface back faces");
    }
    SubsurfacePass.beginFront(apart, set, area);
    try passes.recordPieces(pieces.items[0..seen], passes.subsurface.side, pipelines, fronts, scene, r);
    r.timers.mark(r.vkd, r.command_buffer, r.label, "subsurface");
    if (apart.blur) |blur| {
        passes.subsurface.finish(apart, blur, set, area, .{ .projection = scene.projection, .viewport = viewport });
        r.timers.mark(r.vkd, r.command_buffer, r.label, "subsurface blur");
    }
}

/// Records `side` of `pieces`, with the viewport and scissor already set.
fn recordPieces(passes: *ScenePasses, pieces: []const SubsurfacePass.Piece, side: MeshParts.Side, pipelines: Pipelines, surfaces: SurfaceDrawing, scene: *const Scene, r: Recording) Error!void {
    var last: ?Shaders.ScenePass = null;
    for (pieces) |piece| {
        const first = last != piece.pass;
        last = piece.pass;
        switch (piece.pass) {
            .world => try passes.world_pass.recordOne(pipelines.world, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, scene.list.world.?, scene.constants, scene.frustum, piece.index, side),
            .mesh => {
                if (first) passes.mesh_pass.beginParts(r.vkd, r.command_buffer, pipelines.mesh, r.textures);
                try passes.mesh_pass.recordPart(pipelines.mesh, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, scene.list, scene.draws, scene.constants, piece.index, piece.part, side);
            },
            .skinned => {
                if (first) passes.skinned_pass.beginParts(r.vkd, r.command_buffer, pipelines.skinned, r.textures);
                try passes.skinned_pass.recordPart(pipelines.skinned, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, scene.list, scene.skinned, scene.constants, piece.index, piece.part, side);
            },
        }
    }
}

/// Records the sky behind what the scene drew, after its solids, so it is
/// only drawn where they left the farthest depth, and glass sees it.
fn recordSky(passes: *ScenePasses, builder: PipelineVariants.Builder, key: PipelineVariants.Key, scene: *const Scene, viewport: vk.Viewport, scissor: vk.Rect2D, r: Recording) Error!void {
    const sky = passes.sky orelse return;
    if (sky.lightAddress() == 0) return;
    const pipeline = try sky.drawPipeline(builder, key) orelse return;
    r.vkd.cmdSetViewport(r.command_buffer, 0, &.{viewport});
    r.vkd.cmdSetScissor(r.command_buffer, 0, &.{scissor});
    sky.record(pipeline, r.vkd, r.command_buffer, r.textures, scene.constants);
    r.timers.mark(r.vkd, r.command_buffer, r.label, "sky");
}

/// Records the ground fog in front of the solids and sky, which glass then
/// sees too. Nothing into masks and targets whose depth cannot be read.
fn recordGroundFog(passes: *ScenePasses, builder: PipelineVariants.Builder, scene: *const Scene, viewport: vk.Viewport, scissor: vk.Rect2D, r: Recording) Error!void {
    const prepared = if (scene.ground_fog) |*prepared| prepared else return;
    const rendering = r.rendering orelse return;
    if (rendering.depth.descriptor == null) return;
    const area = try passes.ground_fog_pass.record(builder, prepared, .{
        .vkd = r.vkd,
        .command_buffer = r.command_buffer,
        .context = r.gpu.context,
        .allocator = r.gpu.allocator,
        .textures = r.textures,
        .submitted = r.gpu.submitted,
        .rendering = rendering,
        .viewport = viewport,
        .scissor = scissor,
        .camera = scene.camera,
        .view_projection = scene.view_projection,
        .projection = scene.projection,
    });
    r.glass.drew(area);
    r.timers.mark(r.vkd, r.command_buffer, r.label, "ground fog");
}

/// Records the meshes of `parts`, opaque and masked.
fn recordSolids(passes: *ScenePasses, pipelines: Pipelines, surfaces: SurfaceDrawing, scene: *const Scene, parts: Frame.Parts, viewport: vk.Viewport, scissor: vk.Rect2D, r: Recording) Error!void {
    if (!parts.meshes and !parts.held) return;
    try passes.mesh_pass.record(pipelines.mesh, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, scene.list, parts, scene.draws, scene.constants, viewport, scissor);
    r.timers.mark(r.vkd, r.command_buffer, r.label, "meshes");
    try passes.skinned_pass.record(pipelines.skinned, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, scene.list, parts, scene.skinned, scene.constants, viewport, scissor);
    r.timers.mark(r.vkd, r.command_buffer, r.label, "skinned");
}

/// Records the transparent things of the scene and `particles`, which read its depth to fade before what is solid.
fn recordAmongParticles(passes: *ScenePasses, pipelines: Pipelines, surfaces: SurfaceDrawing, scene: *const Scene, particles: ?ParticlePass.Drawing, viewport: vk.Viewport, scissor: vk.Rect2D, r: Recording) Error!void {
    var fading = particles;
    var rendering = r.rendering orelse return passes.recordTransparent(pipelines, surfaces, scene, particles, .scene, viewport, scissor, r);
    const read = rendering.depth.descriptor;
    if (fading == null or read == null) return passes.recordTransparent(pipelines, surfaces, scene, particles, .scene, viewport, scissor, r);
    // Reverse depth: the near plane is stored as the layer's farthest end.
    fading.?.solids = .{ .depth = read.?, .scale = scene.camera.near * depth.layerRange(.scene).max };
    rendering.shares_depth = true;
    r.glass.shareDepth(true);
    rendering.pause(r.vkd, r.command_buffer);
    rendering.proceed(r.vkd, r.command_buffer);
    try passes.recordTransparent(pipelines, surfaces, scene, fading, .scene, viewport, scissor, r);
    rendering.shares_depth = false;
    r.glass.shareDepth(false);
    rendering.pause(r.vkd, r.command_buffer);
    rendering.proceed(r.vkd, r.command_buffer);
}

/// Records the transparent things and sprites of `layer`, and `particles` among them.
fn recordTransparent(passes: *ScenePasses, pipelines: Pipelines, surfaces: SurfaceDrawing, scene: *const Scene, particles: ?ParticlePass.Drawing, layer: DrawList.Layer, viewport: vk.Viewport, scissor: vk.Rect2D, r: Recording) Error!void {
    if (!r.parts.sprites and !r.parts.transparent) return;
    try passes.transparent_pass.record(scene.transparent, layer, .{
        .world_pass = &passes.world_pass,
        .glass = r.glass,
        .mesh_pass = &passes.mesh_pass,
        .skinned_pass = &passes.skinned_pass,
        .world_pipelines = pipelines.world,
        .mesh_pipelines = pipelines.mesh,
        .skinned_pipelines = pipelines.skinned,
        .sprite_pipelines = pipelines.sprites,
        .surfaces = surfaces,
        .vkd = r.vkd,
        .command_buffer = r.command_buffer,
        .meshes = r.meshes,
        .textures = r.textures,
        .list = scene.list,
        .parts = r.parts,
        .scene = scene.constants,
        .draws = scene.draws,
        .skinned = scene.skinned,
        .sprites = scene.sprites,
        .particles = particles,
        .frustum = scene.frustum,
        .view = scene.camera.view,
        .view_projection = scene.view_projection,
        .viewport = viewport,
        .scissor = scissor,
        .extent = r.extent,
    });
    r.timers.mark(r.vkd, r.command_buffer, r.label, "transparent");
}

/// When each pass needs its pipelines for subsurfaces.
const SubsurfaceNeeds = struct { world: PipelineVariants.SubsurfaceNeed, meshes: PipelineVariants.SubsurfaceNeed, skinned: PipelineVariants.SubsurfaceNeed };

/// All of them even for a scene without some, so the first sprite of a match
/// does not wait for its pipeline, but those for subsurfaces.
fn pipelinesFor(passes: *ScenePasses, builder: PipelineVariants.Builder, key: PipelineVariants.Key, lit_key: PipelineVariants.Key, subsurface: SubsurfaceNeeds) PipelineVariants.Error!Pipelines {
    const roughness_max = if (passes.rays) |rays| rays.roughnessMax() else 0;
    return .{
        .world = try passes.world_pass.pipelinesFor(builder, lit_key, roughness_max, subsurface.world),
        .mesh = try passes.mesh_pass.pipelinesFor(builder, lit_key, roughness_max, subsurface.meshes),
        .skinned = try passes.skinned_pass.pipelinesFor(builder, lit_key, roughness_max, subsurface.skinned),
        .sprites = try passes.sprite_pass.pipelinePair(builder, key),
    };
}

/// Adds what `record` draws scenes without suns' shadow maps with into targets like `key` to `warm_up`.
pub fn warmUp(passes: *const ScenePasses, builder: PipelineVariants.Builder, shaders: *Shaders, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    try passes.warmUpLit(builder, shaders, key.litBySuns(false), warm_up);
    try passes.sprite_pass.warmUp(builder, key, warm_up);
    if (passes.sky) |sky| try sky.warmUp(builder, key, warm_up);
}

/// Adds what is lit, for scenes with or without suns' shadow maps as
/// `lit_key` says (`PipelineVariants.Key.litBySuns`), to `warm_up`.
pub fn warmUpLit(passes: *const ScenePasses, builder: PipelineVariants.Builder, shaders: *Shaders, lit_key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    // The slowest first, so the last one is not left to a single thread.
    try passes.skinned_pass.warmUp(builder, lit_key, warm_up);
    try passes.mesh_pass.warmUp(builder, lit_key, warm_up);
    try passes.world_pass.warmUp(builder, lit_key, warm_up);
    try shaders.warmUpSurfaces(builder, lit_key, warm_up);
}

/// The whole content laid out as `layout` lays out the part it shows.
fn contentViewport(layout: frame_plan.Layout) vk.Viewport {
    const src = layout.placement.src;
    const dst = layout.placement.dst;
    const scale_x = @as(f32, @floatFromInt(dst.width)) / @as(f32, @floatFromInt(src.width));
    const scale_y = @as(f32, @floatFromInt(dst.height)) / @as(f32, @floatFromInt(src.height));
    const height = @as(f32, @floatFromInt(layout.content.height)) * scale_y;
    const y = @as(f32, @floatFromInt(dst.y)) - @as(f32, @floatFromInt(src.y)) * scale_y;
    // Flipped like `Pipeline.flippedViewport`, so clip space keeps +Y up.
    return .{
        .x = @as(f32, @floatFromInt(dst.x)) - @as(f32, @floatFromInt(src.x)) * scale_x,
        .y = y + height,
        .width = @as(f32, @floatFromInt(layout.content.width)) * scale_x,
        .height = -height,
        .min_depth = 0,
        .max_depth = 1,
    };
}

fn rect2d(rect: scaling.Rect) vk.Rect2D {
    return .{
        .offset = .{ .x = @intCast(rect.x), .y = @intCast(rect.y) },
        .extent = .{ .width = rect.width, .height = rect.height },
    };
}
