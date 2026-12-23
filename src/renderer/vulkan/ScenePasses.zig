//! Draws 3D scenes: the world, meshes, and skinned meshes of a draw list as
//! one camera sees them, then its transparent surfaces and sprites far to near.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const DrawList = @import("../DrawList.zig");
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
const MeshPass = @import("MeshPass.zig");
const Meshes = @import("Meshes.zig");
const MeshParts = @import("MeshParts.zig");
const ParticlePass = @import("ParticlePass.zig");
const ParticleView = @import("ParticleView.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const ReflectionProbeList = @import("ReflectionProbeList.zig");
const ReflectionRays = @import("ReflectionRays.zig");
const scene_constants = @import("scene_constants.zig");
const LayerTables = @import("LayerTables.zig");
const Shaders = @import("Shaders.zig");
const SkinnedPass = @import("SkinnedPass.zig");
const SkyPass = @import("SkyPass.zig");
const SpritePass = @import("SpritePass.zig");
const SunShadowPass = @import("SunShadowPass.zig");
const SurfaceDrawing = @import("SurfaceDrawing.zig");
const Textures = @import("Textures.zig");
const TransparentPass = @import("TransparentPass.zig");
const GlassPass = @import("GlassPass.zig");
const WorldPass = @import("WorldPass.zig");

const Mat4 = core.math.Mat4;

/// Owns the passes; free with `deinit` once the GPU is done with them. Main thread only.
pub const ScenePasses = @This();

pub const Error = TransparentPass.Error || ParticleView.Error || ReflectionRays.Error;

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
    frustum: Frustum,
    view_projection: Mat4,
};

/// Which of a draw list's things have materials that scatter light inside
/// and are drawn so (`Material.scattersInside`).
const Scattering = struct {
    world: bool = false,
    meshes: bool = false,
    skinned: bool = false,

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
dynamic_lights: DynamicLights,
reflection_probes: ReflectionProbeList,
layer_tables: LayerTables.Addresses,
/// The most dynamic lights drawn at once; see `Renderer.setDynamicLightsMax`.
dynamic_lights_max: u32 = DynamicLights.lights_max,
/// The frame's scenes, so one drawn in several passes is prepared once.
scenes: std.ArrayList(Scene) = .empty,
/// Drawn behind every scene and lighting it; null for none.
sky: ?*SkyPass = null,
/// The frame's shadows of the sky's suns; null for none.
sun_shadows: ?*const SunShadowPass = null,
/// Orders the frame's particles; null when none are shown.
particle_view: ?*ParticleView = null,
/// Traces what the frame's shiny surfaces mirror; null traces nothing.
rays: ?*ReflectionRays = null,
warned_transparent_scattering: bool = false,

/// `layer_tables` are read by every scene's layered materials.
pub fn init(gpa: std.mem.Allocator, layer_tables: LayerTables.Addresses) std.mem.Allocator.Error!ScenePasses {
    return .{ .gpa = gpa, .dynamic_lights = try .init(gpa), .reflection_probes = .init(gpa), .layer_tables = layer_tables };
}

pub fn deinit(passes: *ScenePasses, builder: PipelineVariants.Builder) void {
    passes.mesh_pass.deinit(builder);
    passes.skinned_pass.deinit(builder);
    passes.sprite_pass.deinit(builder);
    passes.world_pass.deinit(builder);
    passes.particle_pass.deinit(builder);
    passes.transparent_pass.deinit(passes.gpa);
    passes.dynamic_lights.deinit();
    passes.reflection_probes.deinit();
    passes.scenes.deinit(passes.gpa);
}

/// Forgets the last frame's scenes.
pub fn reset(passes: *ScenePasses) void {
    passes.scenes.clearRetainingCapacity();
    passes.transparent_pass.reset();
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
    try passes.dynamic_lights.build(if (dynamic) list.lights.items else &.{}, camera.view, .fromPerspective(projection), passes.dynamic_lights_max);
    try passes.reflection_probes.build(if (reflected) list.reflection_probes else &.{}, textures, frustum);
    const clouds: []const core.math.Aabb = if (passes.particle_view) |view| (if (list.particles) view.cloudsNow() else &.{}) else &.{};
    const transparent = try passes.transparent_pass.prepare(passes.gpa, list, clouds, camera.view, view_projection, frustum, DynamicLights.Projection.fromPerspective(projection).scale_y);
    const sun_shadows: SunShadowPass.ForScene = if (passes.sun_shadows) |shadows| shadows.forScene(list, light) else .{};
    const draws = try MeshPass.prepare(arena, list);
    const skinned = try SkinnedPass.prepare(arena, list);
    const traced: vk.DeviceAddress = if (passes.rays) |rays| (if (light == .all) try rays.prepareScene(context, allocator, arena, meshes, textures, .{
        .list = list,
        .draws = draws,
        .skinned = skinned,
        .frustum = frustum,
        .probes = passes.reflection_probes.probes.items,
        .lights = if (passes.dynamic_lights_max == 0) &.{} else list.lights.items,
    }, submitted) else 0) else 0;
    try passes.scenes.append(passes.gpa, .{
        .list = list,
        .camera = camera,
        .aspect = aspect,
        .brightness = brightness,
        .light = light,
        .has_sun_shadows = sun_shadows.address != 0,
        .has_traced = traced != 0,
        .scattering = passes.scatteringOf(list),
        .constants = try scene_constants.write(arena, camera.view, projection, &passes.dynamic_lights, passes.reflection_probes.probes.items, passes.layer_tables, if (passes.sky) |sky| sky.lightAddress() else 0, sun_shadows, traced, brightness, @floatCast(list.time_seconds)),
        .draws = draws,
        .skinned = skinned,
        .sprites = try passes.sprite_pass.prepare(arena, textures, list.sprites.items, passes.transparent_pass.order(transparent)),
        .transparent = transparent,
        .view_projection = view_projection,
        .frustum = frustum,
    });
    return @intCast(passes.scenes.items.len - 1);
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
    return passes.transparent_pass.mayPause(passes.scenes.items[index].transparent);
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
    /// Of the colour target.
    extent: vk.Extent2D,
};

/// Records scene `index` of `scenes` into targets like `key`.
pub fn record(passes: *ScenePasses, builder: PipelineVariants.Builder, key: PipelineVariants.Key, index: u32, r: Recording) Error!void {
    const scene = &passes.scenes.items[index];
    const lit_key = key.litBySuns(scene.has_sun_shadows).tracing(scene.has_traced);
    // Reflection captures are drawn once, so theirs cannot come later.
    const subsurface: PipelineVariants.Need = if (key.isMask()) .not else if (scene.light == .all) .soon else .now;
    const pipelines = try passes.pipelinesFor(builder, key, lit_key, .{
        .world = if (scene.scattering.world and r.parts.world) subsurface else .not,
        .meshes = if (scene.scattering.meshes and (r.parts.meshes or r.parts.held)) subsurface else .not,
        .skinned = if (scene.scattering.skinned and (r.parts.meshes or r.parts.held)) subsurface else .not,
    });
    const particles: ?ParticlePass.Drawing = if (scene.particles) |of| try passes.particle_pass.drawingOf(builder, key, passes.particle_view.?.ordered(of)) else null;
    const surfaces: SurfaceDrawing = .{ .shaders = r.shaders, .builder = builder, .arena = r.arena, .textures = r.textures, .key = lit_key, .subsurface = subsurface };
    const scissor = rect2d(r.layout.placement.dst);
    const viewport = contentViewport(r.layout);
    const scene_viewport = depth.layerViewport(viewport, .scene);
    if (r.parts.world) {
        if (scene.list.world) |world| {
            try passes.world_pass.record(pipelines.world, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, world, scene.constants, scene.frustum, scene_viewport, scissor);
        }
        r.timers.mark(r.vkd, r.command_buffer, r.label, "world");
    }
    var scene_parts = r.parts;
    scene_parts.held = false;
    try passes.recordSolids(pipelines, surfaces, scene, scene_parts, viewport, scissor, r);
    if (r.parts.world) try passes.recordSky(builder, key, scene, scene_viewport, scissor, r);
    try passes.recordTransparent(pipelines, surfaces, scene, particles, .scene, viewport, scissor, r);
    if (r.parts.held) {
        try passes.recordSolids(pipelines, surfaces, scene, .only_held, viewport, scissor, r);
        r.glass.drewSolids();
        try passes.recordTransparent(pipelines, surfaces, scene, null, .held, viewport, scissor, r);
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

/// Records the meshes of `parts`, opaque and masked.
fn recordSolids(passes: *ScenePasses, pipelines: Pipelines, surfaces: SurfaceDrawing, scene: *const Scene, parts: Frame.Parts, viewport: vk.Viewport, scissor: vk.Rect2D, r: Recording) Error!void {
    if (!parts.meshes and !parts.held) return;
    try passes.mesh_pass.record(pipelines.mesh, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, scene.list, parts, scene.draws, scene.constants, viewport, scissor);
    r.timers.mark(r.vkd, r.command_buffer, r.label, "meshes");
    try passes.skinned_pass.record(pipelines.skinned, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, scene.list, parts, scene.skinned, scene.constants, viewport, scissor);
    r.timers.mark(r.vkd, r.command_buffer, r.label, "skinned");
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
const SubsurfaceNeeds = struct { world: PipelineVariants.Need, meshes: PipelineVariants.Need, skinned: PipelineVariants.Need };

/// All of them even for a scene without some, so the first sprite of a match
/// does not wait for its pipeline, but those for subsurfaces.
fn pipelinesFor(passes: *ScenePasses, builder: PipelineVariants.Builder, key: PipelineVariants.Key, lit_key: PipelineVariants.Key, subsurface: SubsurfaceNeeds) PipelineVariants.Error!Pipelines {
    const roughness_max = if (passes.rays) |rays| rays.settings.roughness_max else 0;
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
