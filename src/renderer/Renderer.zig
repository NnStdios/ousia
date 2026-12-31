//! The boundary between the game and the GPU. The game builds a `DrawList`
//! each frame and hands it to `draw`, or says itself how the frame is put
//! together with a `Frame` and `drawFrame`; it never sees a backend object, and
//! no backend type appears in this file's public API. Everything behind it
//! (`vulkan/`) can be replaced without touching callers.
//!
//! Conventions callers rely on: 2D draws are in content pixels
//! (`contentSize`), origin top-left, +Y down; colours are linear RGBA 0..1.
//! How content maps onto the window (stretched, fitted, centred; drawn
//! sharp or at a fixed resolution) is set with `setScaling`. Textures are handles
//! (`Texture`) the renderer owns; a stale handle is detected, never drawn
//! as another texture. Meshes are handles too (`Mesh`), drawn in a 3D
//! scene under the 2D quads: world units are metres, +Y up, +Z forward.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const Backend = @import("vulkan/Backend.zig");
const DrawList = @import("DrawList.zig");
const Frame = @import("Frame.zig");
const GlassDetail = @import("GlassDetail.zig");
const Mesh = @import("Mesh.zig");
const ParticleBurst = @import("ParticleBurst.zig");
const ParticleCounts = @import("ParticleCounts.zig");
const ParticleShape = @import("ParticleShape.zig");
const GroundFog = @import("GroundFog.zig");
const LooseGround = @import("LooseGround.zig");
const LooseGroundSkin = @import("LooseGroundSkin.zig");
const GroundFogQuality = @import("GroundFogQuality.zig");
const ParticleWorld = @import("ParticleWorld.zig");
const Weather = @import("Weather.zig");
const Shader = @import("Shader.zig");
const Sky = @import("Sky.zig");
const SubsurfaceScattering = @import("SubsurfaceScattering.zig");
const LightShadows = @import("LightShadows.zig");
const Overlay = @import("Overlay.zig");
const SunShadows = @import("SunShadows.zig");
const TracedReflections = @import("TracedReflections.zig");
const Texture = @import("Texture.zig");
const VulkanHost = @import("VulkanHost.zig");
const WarmUpProgress = @import("WarmUpProgress.zig");
const passes = @import("passes.zig");
const scaling = @import("scaling.zig");

/// Create with `create`, free with `destroy` before the window and the
/// Vulkan library go. Main thread only.
pub const Renderer = @This();

/// Startup failures; the reason is logged before returning.
pub const Error = Backend.Error;

/// Failures that end rendering (device lost, out of memory, ...); the
/// reason is logged before returning.
pub const DrawError = Backend.DrawError;

/// Texture creation failures (bad size or data, out of memory or slots);
/// the reason is logged before returning.
pub const TextureError = Backend.TextureError;

/// Texture update failures (destroyed texture, region outside it, wrong
/// byte count, out of memory); the reason is logged before returning.
pub const TextureUpdateError = Backend.TextureUpdateError;

/// Mesh creation failures (bad indices, out of memory or slots); the
/// reason is logged before returning.
pub const MeshError = Backend.MeshError;

/// Shader creation failures (a bad shader, out of slots); the reason is
/// logged before returning.
pub const ShaderError = Backend.ShaderError;

/// Failures of `setParticleWorld` (out of memory); the reason is logged before returning.
pub const ParticleWorldError = Backend.ParticleWorldError;

/// Failures of `setGroundFogs` (a fog that cannot be made, out of memory);
/// the reason is logged before returning.
pub const GroundFogError = Backend.GroundFogError;
/// Why loose ground cannot be set.
pub const LooseGroundError = Backend.LooseGroundError;

/// Where the renderer keeps files between launches (the pipeline cache).
pub const Storage = Backend.Storage;

backend: *Backend,
/// What `draw` fills.
standard: Frame,
/// What the passes in `passes.zig` draw with.
shaders: passes.Shaders,
/// How `passes.standard` shows the scene; see `setLook`.
look: passes.Look = .{},

/// Brings up rendering for `window`. `library`, `window`, and `storage.dir`
/// must outlive the renderer. `gpa` owns its memory and must be thread-safe,
/// as shaders compile on other threads.
pub fn create(gpa: std.mem.Allocator, storage: Storage, library: *const platform.VulkanLibrary, window: *platform.Window) Error!Renderer {
    return createOn(gpa, storage, library, window, null);
}

/// `create`, on Vulkan objects a `host` makes, such as a headset's software;
/// null is `create`. `vulkanHandles` then says what they are.
pub fn createOn(gpa: std.mem.Allocator, storage: Storage, library: *const platform.VulkanLibrary, window: *platform.Window, host: ?VulkanHost) Error!Renderer {
    var renderer: Renderer = .{
        .backend = try Backend.create(gpa, storage, library, window, host),
        .standard = .init(gpa),
        .shaders = undefined,
    };
    renderer.shaders = passes.Shaders.create(&renderer) catch unreachable; // the first few always fit
    return renderer;
}

/// Waits for the GPU, saves caches, and frees everything.
pub fn destroy(renderer: *Renderer) void {
    renderer.standard.deinit();
    renderer.backend.destroy();
}

/// What it draws with, for the `VulkanHost` it was created on.
pub fn vulkanHandles(renderer: *const Renderer) VulkanHost.Handles {
    return renderer.backend.handles();
}

/// Waits until the GPU has finished every frame, as before images it drew into (`Frame.show`) go.
pub fn waitIdle(renderer: *Renderer) DrawError!void {
    return renderer.backend.waitIdle();
}

/// Creates a texture from `desc` and returns its handle; the next `draw`
/// can use it. The pixel data is copied during the call and reaches the GPU
/// with the next drawn frame, so nothing waits for the GPU.
pub fn createTexture(renderer: *Renderer, desc: Texture.Desc) TextureError!Texture {
    return renderer.backend.createTexture(desc);
}

/// Creates a cubemap for frames to draw with `Frame.keep`; see
/// `Texture.CubeDesc`. Nothing samples it until a frame has kept a face in it.
/// Free it with `destroyTexture`.
pub fn createCubemap(renderer: *Renderer, desc: Texture.CubeDesc) TextureError!Texture {
    return renderer.backend.createCubemap(desc);
}

/// Replaces `region` of `texture` with `pixels` (tightly packed rows in the
/// texture's format). Copied during the call; the next drawn frame shows
/// it. Updates of one texture apply in call order.
pub fn updateTexture(renderer: *Renderer, texture: Texture, region: Texture.Region, pixels: []const u8) TextureUpdateError!void {
    return renderer.backend.updateTexture(texture, region, pixels);
}

/// Frees `texture` without waiting: it stops drawing at once and its memory
/// is freed once frames in flight are done. A handle that was already
/// destroyed is logged and ignored.
pub fn destroyTexture(renderer: *Renderer, texture: Texture) void {
    renderer.backend.destroyTexture(texture);
}

/// Creates a mesh from `desc` and returns its handle; the next `draw` can
/// use it. The data is copied during the call and reaches GPU memory with
/// the next drawn frame, so nothing waits for the GPU.
pub fn createMesh(renderer: *Renderer, desc: Mesh.Desc) MeshError!Mesh {
    return renderer.backend.createMesh(desc);
}

/// Frees `mesh` without waiting: it stops drawing at once and its memory is
/// freed once frames in flight are done. A handle that was already
/// destroyed is logged and ignored.
pub fn destroyMesh(renderer: *Renderer, mesh: Mesh) void {
    renderer.backend.destroyMesh(mesh);
}

/// Creates a shader for `DrawList.Quad.shader`, `Frame.fullscreen`, or `Material.shader`; the
/// next frame drawn can use it. Compiled for the GPU by `warmUp` or the first
/// time it is drawn, whichever is first.
pub fn createShader(renderer: *Renderer, desc: Shader.Desc) ShaderError!Shader {
    return renderer.backend.createShader(desc);
}

/// Frees `shader` without waiting; quads and surfaces using it draw without it and
/// full-screen passes not at all. A handle
/// that was already destroyed is logged and ignored.
pub fn destroyShader(renderer: *Renderer, shader: Shader) void {
    renderer.backend.destroyShader(shader);
}

/// Replaces the layers that surfaces can have over them, whatever their material (`Overlay`);
/// null takes them away. A list says what they read (`DrawList.overlays`), and
/// each thing drawn which of them reach it, which are compiled in the
/// background the first time something has them.
pub fn setOverlays(renderer: *Renderer, overlays: ?Overlay.Shaders) ShaderError!void {
    return renderer.backend.setOverlays(overlays);
}

/// Draws `list`, as `passes.standard` does, and presents it. Returns false
/// without drawing when the window has no drawable area (minimised). `list`
/// is only read during the call.
pub fn draw(renderer: *Renderer, list: *const DrawList) DrawError!bool {
    renderer.standard.reset(list.clear_color);
    passes.standard(&renderer.standard, renderer, list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPass => unreachable, // its targets are its own
    };
    return renderer.drawFrame(&renderer.standard);
}

/// Compiles everything `frame` would draw with in the background, and every
/// quad shader when it draws quads and every surface shader when it draws a scene, so drawing it later does not wait. Draws
/// nothing; `frame` is only read during the call. Without it, or before it is
/// done, shaders compile the first time they are drawn, which can be felt
/// until the pipeline cache has them. Does nothing while the window has no
/// drawable area.
pub fn warmUp(renderer: *Renderer, frame: *const Frame) DrawError!void {
    return renderer.backend.warmUp(frame);
}

/// How far `warmUp` has come, for a loading screen.
pub fn warmUpProgress(renderer: *Renderer) WarmUpProgress {
    return renderer.backend.warmUpProgress();
}

/// Draws `frame`'s passes and presents what is on the screen. Returns false
/// without drawing when the window has no drawable area (minimised). `frame`
/// and the lists it draws are only read during the call.
pub fn drawFrame(renderer: *Renderer, frame: *const Frame) DrawError!bool {
    return renderer.backend.drawFrame(frame);
}

/// Changes how content is placed in the window and drawn; applies from the
/// next frame. Cheap, except that a new content size for `fixed`
/// resolution rebuilds an offscreen image (a short GPU wait).
pub fn setScaling(renderer: *Renderer, settings: scaling.Scaling) void {
    renderer.backend.setScaling(settings);
}

/// Turns vsync on (presenting waits for the display, no tearing) or off
/// (the lowest latency the driver offers). A change rebuilds the swapchain
/// before the next frame, a short GPU wait.
pub fn setVsync(renderer: *Renderer, vsync: bool) void {
    renderer.backend.setVsync(vsync);
}

/// Changes how `passes.standard` shows the scene; applies from the next frame.
pub fn setLook(renderer: *Renderer, look: passes.Look) void {
    renderer.look = look;
}

/// Reports each frame's CPU zones and GPU passes to `probe`, whose profile
/// must outlive the renderer or be replaced first. GPU times arrive a few
/// frames late. Not called: nothing is measured.
pub fn setProfile(renderer: *Renderer, probe: core.FrameProfile.Probe) void {
    renderer.backend.setProfile(probe);
}

/// Draws at most `max` of a draw list's dynamic lights at once (those
/// nearest the camera), and never more than `dynamic_lights_max` in the
/// renderer's root. Applies from the next frame.
pub fn setDynamicLightsMax(renderer: *Renderer, max: u32) void {
    renderer.backend.setDynamicLightsMax(max);
}

/// Peels at most `max` layers of transparent things that one far-to-near
/// order cannot draw right (concave ones, ones crossing each other, and the
/// sprites crossing them), so they are in order per pixel; past them, the
/// rest is drawn in that order. 0 peels none, the cheapest; at most
/// `transparent_layers_limit` in the renderer's root. Applies from the next frame.
pub fn setTransparentLayersMax(renderer: *Renderer, max: u32) void {
    renderer.backend.setTransparentLayersMax(max);
}

/// Lets glass bend and blur what is behind it, read from a copy made before
/// each piece (the default), or, off, only tint it by blending, copying
/// nothing: the cheapest, as glass then draws like any transparent surface.
/// Applies from the next frame.
pub fn setGlassRefraction(renderer: *Renderer, on: bool) void {
    renderer.backend.setGlassRefraction(on);
}

/// Lets glass give up its costliest parts with distance as `detail` says,
/// before each material's own `Material.glass_detail`; `GlassDetail.full`
/// keeps them all. Applies from the next frame.
pub fn setGlassDetail(renderer: *Renderer, detail: GlassDetail) void {
    renderer.backend.setGlassDetail(detail);
}

/// Follows dispersive glass at `count` wavelengths, clamped to 1 to
/// `glass_spectrum_samples_max` in the renderer's root: more is a smoother rainbow, 1
/// disperses nothing and is the cheapest. Applies from the next frame.
pub fn setGlassSpectrumSamples(renderer: *Renderer, count: u32) void {
    renderer.backend.setGlassSpectrumSamples(count);
}

/// Lets the relief of materials that hold its horizons
/// (`Material.horizons_even`) shade them from live lights and suns casting
/// shadows (the default); off draws them as any other, at no cost. Cheap to
/// call every frame. Applies from the next frame, but the first time such a
/// material is seen its shader is compiled in the background.
pub fn setReliefShadows(renderer: *Renderer, on: bool) void {
    renderer.backend.setReliefShadows(on);
}

/// Sets how surfaces that scatter light inside are drawn. Cheap to call every
/// frame. Applies from the next frame, but the first time some are seen the
/// light spreads once that is compiled in the background.
pub fn setSubsurfaceScattering(renderer: *Renderer, scattering: SubsurfaceScattering) void {
    renderer.backend.setSubsurfaceScattering(scattering);
}

/// Draws `sky` behind every 3D scene, where nothing else was drawn, and
/// lights scenes by it: what answers the sky (`DrawList.SkyResponse`), and
/// what has no baked light, follow it as it changes. Null draws no sky and
/// lights what has no baked light with a fixed sun and sky. Cheap to call
/// every frame: the sky's tables are only remade when it changes, which
/// costs a few dispatches. Applies from the next frame.
pub fn setSky(renderer: *Renderer, sky: ?Sky) void {
    renderer.backend.setSky(sky);
}

/// Sets how the shadows of the sky's suns are drawn, for those casting them
/// (`Sky.Sun.Use.shadowed`). Cheap to call every frame; a new size makes the
/// shadow maps anew. From the next frame, but see `drawsSunShadows`.
pub fn setSunShadows(renderer: *Renderer, shadows: SunShadows) void {
    renderer.backend.setSunShadows(shadows);
}

/// Sets how the shadows of dynamic lights are drawn. Cheap to call every
/// frame; a new size or count makes the shadow maps anew.
pub fn setLightShadows(renderer: *Renderer, shadows: LightShadows) void {
    renderer.backend.setLightShadows(shadows);
}

/// Whether the last frame drawn had the shadows of the sky's suns. The first
/// time a sun casts any they are compiled in the background, seconds without
/// the pipeline cache, and such suns light softly meanwhile. When this
/// changes, what was captured of the scene (`ReflectionProbes`) must be
/// captured again to match.
pub fn drawsSunShadows(renderer: *const Renderer) bool {
    return renderer.backend.drawsSunShadows();
}

/// Sets how surfaces shiny enough mirror moving things, which reflection
/// probes do not hold, and the map, by tracing rays: off unless asked for, and
/// nothing on a GPU without ray tracing. Meshes in `DrawList.Layer.scene` and
/// the world are mirrored, tinted by glass in between. Without
/// `TracedReflections.map`, `DrawList.World.blocker` hides the meshes.
/// Applies from the next frame.
pub fn setTracedReflections(renderer: *Renderer, reflections: TracedReflections) void {
    renderer.backend.setTracedReflections(reflections);
}

/// Sets whether clear glass that bends light is followed by rays, on a GPU
/// that can trace them: through its own faces from every side, to what is
/// behind it, on the screen or not. Off unless asked for; then, and for glass
/// frosted by a roughness over 0.1, the picture on the screen is bent.
/// Applies from the next frame. With it, reflections show the map
/// whatever `TracedReflections.map` says.
pub fn setTracedGlass(renderer: *Renderer, on: bool) void {
    renderer.backend.setTracedGlass(on);
}

/// Whether `DrawList.World.blocker` is read: surfaces mirror moving things by
/// `setTracedReflections` but not the map, and the GPU can trace rays.
pub fn readsBlocker(renderer: *const Renderer) bool {
    return renderer.backend.readsBlocker();
}

/// Plays `burst`, its particles born with the next frame drawn and shown by
/// every draw list with `DrawList.particles` set. They live on the GPU and
/// cannot be read back; those the pool has no room for are dropped. Moves
/// nothing by itself: see `stepParticles`.
pub fn playParticles(renderer: *Renderer, burst: ParticleBurst) std.mem.Allocator.Error!void {
    return renderer.backend.playParticles(burst);
}

/// Lights weather, and what else is `ParticleEmitter.lit`, with `baked`: the light baked round the view but for the sky's,
/// linear RGB, what a white surface sends back of it. With it only suns casting shadows light them, as others are baked
/// too. Null where nothing is baked. Main thread only.
pub fn setParticleLight(renderer: *Renderer, baked: ?[3]f32) void {
    renderer.backend.setParticleLight(baked);
}

/// Has `weather` be in the air from the next frame drawn, as if it had been
/// there for long, copied during the call. Call every frame with where its
/// middle, wind, and light then are, before `stepParticles`; with other
/// emitters, or none, what was there before fades out. Its
/// particles are among those of `playParticles`, of which they take at most
/// half of `setParticlesMax`. Needs `setParticleWorld` first, or it falls through everything.
pub fn setWeather(renderer: *Renderer, weather: Weather) std.mem.Allocator.Error!void {
    return renderer.backend.setWeather(weather);
}

/// Moves every particle played so far by `seconds`, with the next frame drawn.
pub fn stepParticles(renderer: *Renderer, seconds: f32) void {
    renderer.backend.stepParticles(seconds);
}

/// Removes every particle at once. Call before destroying textures they use.
pub fn clearParticles(renderer: *Renderer) void {
    renderer.backend.clearParticles();
}

/// Lets at most `max` particles live at once, and never more than
/// `particles_limit` in the renderer's root; those alive over a lowered one
/// finish, and 0 plays none. Memory is taken for a power of two of them, 60
/// bytes each, once particles are first shown; raising `max` past it removes
/// those alive. Applies from the next frame.
pub fn setParticlesMax(renderer: *Renderer, max: u32) void {
    renderer.backend.setParticlesMax(max);
}

/// Has particles that collide (`ParticleEmitter.collision`) do so with
/// `world`, until another is set. Copied during the call, 10 MB for a map of
/// 100000 triangles, and freed from the GPU only with the renderer: hand over
/// an empty one to be rid of it. From the next frame drawn.
pub fn setParticleWorld(renderer: *Renderer, world: *const ParticleWorld) ParticleWorldError!void {
    return renderer.backend.setParticleWorld(world);
}

/// Has particles that collide do so with `shapes` too, copied during the
/// call, which push and carry them as they move. Call once a frame with all
/// there are, at most 128, where they are drawn, before `stepParticles` or after.
pub fn setParticleShapes(renderer: *Renderer, shapes: []const ParticleShape) void {
    renderer.backend.setParticleShapes(shapes);
}

/// Puts `fogs` in place of every ground fog, copied during the call, which
/// lie at rest from the next frame drawn; scenes show them with
/// `DrawList.ground_fog`. At most `GroundFog.fogs_max`; more are left out,
/// logged once. Each takes images of up to 15 MB once shown. On failure the
/// old ones stay.
pub fn setGroundFogs(renderer: *Renderer, fogs: []const GroundFog.Desc) GroundFogError!void {
    return renderer.backend.setGroundFogs(fogs);
}

/// Lets ground fogs move on by `seconds`, `stirrers` being everything that
/// moves in them now, copied during the call. Call once a frame; without
/// seconds the fogs hold still. Stirrers past 64 are left out, the farthest
/// from any fog first.
pub fn stepGroundFog(renderer: *Renderer, seconds: f32, stirrers: []const GroundFog.Stirrer) void {
    renderer.backend.stepGroundFog(seconds, stirrers);
}

/// Puts `ground` in place of the loose ground there was, with none of it
/// lying anywhere until `setLooseGroundShares`; null takes it away. What
/// `ground` points to must stay as it is until then. Scenes show it with
/// `DrawList.loose_ground`, once `setLooseGroundShapes` was called. Once shown
/// it takes 100 MB on the GPU, and 20 KB for each of its sheets.
pub fn setLooseGround(renderer: *Renderer, ground: ?LooseGround) LooseGroundError!void {
    return renderer.backend.setLooseGround(ground);
}

/// Gives the loose ground there is the closed meshes it is drawn with, which end just where its floors do; nothing is drawn
/// of sheets that have none in `skin`. All of it is copied. Null, or another ground, takes them away.
pub fn setLooseGroundSkin(renderer: *Renderer, skin: ?*const LooseGroundSkin) LooseGroundError!void {
    return renderer.backend.setLooseGroundSkin(skin);
}

/// Says how much of the loose ground each of its samples gets of what lies in
/// the open, 255 for `LooseGround.share_most` times as much; copied. Does nothing when
/// there are not as many as samples. What was pressed in stays.
pub fn setLooseGroundShares(renderer: *Renderer, shares: []const u8) void {
    renderer.backend.setLooseGroundShares(shares);
}

/// Changes the loose ground's `fine_parts`. Does nothing for one it cannot have.
pub fn setLooseGroundFineness(renderer: *Renderer, fine_parts: u32) void {
    renderer.backend.setLooseGroundFineness(fine_parts);
}

/// Sets what presses into loose ground, by `LooseGround.Press.shape`; copied
/// during the call. Call before the first press.
pub fn setLooseGroundShapes(renderer: *Renderer, shapes: []const LooseGround.Shape) LooseGroundError!void {
    return renderer.backend.setLooseGroundShapes(shapes);
}

/// Sets the image that `LooseGround.Press.spread` is in, laid out as
/// `LooseGround.SpreadImage` says; null for none. It must stay until another is set.
pub fn setLooseGroundSpreads(renderer: *Renderer, image: ?Texture) void {
    renderer.backend.setLooseGroundSpreads(image);
}

/// Presses into the loose ground once, over what was pressed before, and keeps it for when the camera comes
/// back to it, in `place`, below `LooseGround.presses_max`, in place of what was there: what this does not hide
/// of that is gone. An invalid press does nothing.
pub fn pressLooseGround(renderer: *Renderer, place: u32, press: LooseGround.Press) std.mem.Allocator.Error!void {
    return renderer.backend.pressLooseGround(place, press);
}

/// As `pressLooseGround`, but for the next frame only, and not kept, at most `LooseGround.passing_max` a frame:
/// for what moves through it right now, before whoever keeps account of it says so.
pub fn pressLooseGroundNow(renderer: *Renderer, press: LooseGround.Press) std.mem.Allocator.Error!void {
    return renderer.backend.pressLooseGroundNow(press);
}

/// Takes back everything pressed into the loose ground.
pub fn smoothLooseGround(renderer: *Renderer) void {
    renderer.backend.smoothLooseGround();
}

/// Lets the loose ground move on by `seconds`, lying as `state` says. Call once a frame.
pub fn stepLooseGround(renderer: *Renderer, seconds: f32, state: LooseGround.State) void {
    renderer.backend.stepLooseGround(seconds, state);
}

/// Sets how finely ground fog is drawn. Cheap to call every frame. Applies from the next.
pub fn setGroundFogQuality(renderer: *Renderer, quality: GroundFogQuality) void {
    renderer.backend.setGroundFogQuality(quality);
}

/// How many particles there were a few frames ago.
pub fn particleCounts(renderer: *const Renderer) ParticleCounts {
    return renderer.backend.particleCounts();
}

/// The size draw lists are laid out in, in content pixels: the scaling's
/// content size, or the window's drawable size when it follows the window.
pub fn contentSize(renderer: *const Renderer) scaling.Size {
    return renderer.backend.contentSize();
}

/// The pixels of a target of scale 1 (`Frame.Size`), as of the last frame.
pub fn targetSize(renderer: *const Renderer) scaling.Size {
    return renderer.backend.targetSize();
}

/// The content point under `window_point` (window pixels, not logical
/// units), or null over the black bars or while minimised. For cursor
/// positions; relative mouse motion should stay unmapped.
pub fn contentPoint(renderer: *const Renderer, window_point: [2]f32) ?[2]f32 {
    const placed = renderer.backend.placement() orelse return null;
    return placed.toContent(window_point);
}
