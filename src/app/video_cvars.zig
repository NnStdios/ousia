//! The cvars for how the game is shown, which every game has: window mode and
//! size, content scaling, and the renderer's own settings.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const renderer = @import("renderer");

/// What the cvars default to.
pub const Defaults = struct {
    window: platform.Window.Config,
    scaling: renderer.scaling.Scaling = .{},
};

/// The `content_*` value that follows the window.
const follow_window = 0;

/// Bounds for `window_width` and `window_height`, in logical units.
const min_window_size = 320;
const max_window_size = 16384;

/// Registers them all.
pub fn register(cvars: *core.CvarRegistry, defaults: Defaults) core.CvarRegistry.Error!void {
    try registerWindowCvars(cvars, defaults.window);
    const content = defaults.scaling.content_size;
    _ = try cvars.register(.{
        .name = "content_width",
        .description = "Width the game is laid out in, in pixels; 0 follows the window",
        .default = .{ .integer = if (content) |size| size.width else follow_window },
        .min = follow_window,
        .max = max_window_size,
    });
    _ = try cvars.register(.{
        .name = "content_height",
        .description = "Height the game is laid out in, in pixels; 0 follows the window",
        .default = .{ .integer = if (content) |size| size.height else follow_window },
        .min = follow_window,
        .max = max_window_size,
    });
    _ = try cvars.register(.{
        .name = "content_scale_mode",
        .description = "How content fits the window: 0 stretch, 1 fit with bars, 2 center 1:1, 3 whole-number scale",
        .default = .{ .integer = @backingInt(defaults.scaling.mode) },
        .min = 0,
        .max = @backingInt(renderer.scaling.Mode.integer),
        .choices = &.{ "stretch", "fit with bars", "center 1:1", "whole-number scale" },
    });
    _ = try cvars.register(.{
        .name = "content_scale_resolution",
        .description = "0 draws sharp at the window resolution, 1 draws at the content size and scales it",
        .default = .{ .integer = @backingInt(defaults.scaling.resolution) },
        .min = 0,
        .max = @backingInt(renderer.scaling.Resolution.fixed),
        .choices = &.{ "window resolution", "content resolution" },
    });
    _ = try cvars.register(.{
        .name = "content_scale_filter",
        .description = "Scaling filter for content_scale_resolution 1: 0 nearest (blocky), 1 linear (smooth)",
        .default = .{ .integer = @backingInt(defaults.scaling.filter) },
        .min = 0,
        .max = @backingInt(renderer.scaling.Filter.linear),
        .choices = &.{ "nearest", "linear" },
    });
    _ = try cvars.register(.{
        .name = "render_vsync",
        .description = "Wait for the display before showing each frame: no tearing, more latency; off shows frames as soon as they are drawn",
        .flags = .initOne(.client),
        .default = .{ .boolean = true },
    });
    _ = try cvars.register(.{
        .name = "render_dynamic_lights_max",
        .description = "Most dynamic lights drawn at once, nearest first; lower is faster with many lights in view",
        .flags = .initOne(.client),
        .default = .{ .integer = 256 },
        .min = 0,
        .max = renderer.dynamic_lights_max,
    });
    _ = try cvars.register(.{
        .name = "render_tone_mapping",
        .description = "Ease very bright light to white, in place of cutting it off at the brightest the screen can show",
        .flags = .initOne(.client),
        .default = .{ .boolean = true },
    });
    _ = try cvars.register(.{
        .name = "render_bloom",
        .description = "Let very bright light glow over what is around it",
        .flags = .initOne(.client),
        .default = .{ .boolean = false },
    });
    _ = try cvars.register(.{
        .name = "render_bloom_strength",
        .description = "How bright render_bloom's glow is",
        .flags = .initOne(.client),
        .default = .{ .floating = renderer.passes.bloom_strength_default },
        .min = 0,
        .max = 4,
    });
    _ = try cvars.register(.{
        .name = "render_reflection_probes",
        .description = "Let shiny surfaces mirror the room around them, captured as a map loads; off mirrors only the light falling on them",
        .flags = .initOne(.client),
        .default = .{ .boolean = true },
    });
    _ = try cvars.register(.{
        .name = "render_reflection_probe_size",
        .description = "Pixels along each side of a reflection probe's capture; larger is sharper and takes more memory and loading; applies when they are next captured",
        .flags = .initOne(.client),
        .default = .{ .integer = 128 },
        .min = 16,
        .max = 512,
    });
    _ = try cvars.register(.{
        .name = "render_reflection_probe_bounces",
        .description = "How many times reflection probes are captured as a map loads, each seeing the last one's reflections; 2 or more lets shiny things show each other's reflections, and takes twice the probes' memory",
        .flags = .initOne(.client),
        .default = .{ .integer = 1 },
        .min = 1,
        .max = renderer.ReflectionProbes.bounces_max,
    });
    _ = try cvars.register(.{
        .name = "render_glass_refraction",
        .description = "Let glass bend and blur what is behind it; off only tints it, which is cheaper with much glass in view",
        .flags = .initOne(.client),
        .default = .{ .boolean = true },
    });
    _ = try cvars.register(.{
        .name = "render_glass_spectrum_samples",
        .description = "Colours light through dispersive glass is split into; more is a smoother rainbow, 1 splits none and is the cheapest",
        .flags = .initOne(.client),
        .default = .{ .integer = renderer.glass_spectrum_samples_default },
        .min = 1,
        .max = renderer.glass_spectrum_samples_max,
    });
    _ = try cvars.register(.{
        .name = "render_relief_shadows",
        .description = "Let the grooves and bumps of materials made for it shade themselves as lights move; off is cheaper",
        .flags = .initOne(.client),
        .default = .{ .boolean = true },
    });
    try registerSubsurface(cvars);
    try registerGroundFog(cvars);
    try registerGlassDetail(cvars);
    try registerSunShadows(cvars);
    try registerLightShadows(cvars);
    try registerTracedReflections(cvars);
    _ = try cvars.register(.{
        .name = "render_transparent_layers_max",
        .description = "Layers of crossing or hollow transparent things sorted per pixel, so they overlap right; 0 sorts only whole things and is the cheapest",
        .flags = .initOne(.client),
        .default = .{ .integer = renderer.transparent_layers_default },
        .min = 0,
        .max = renderer.transparent_layers_limit,
    });
    _ = try cvars.register(.{
        .name = "render_warm_up",
        .description = "Compile shaders in the background while loading, so drawing something for the first time does not stutter; applies at the next start",
        .flags = .initOne(.client),
        .default = .{ .boolean = true },
    });
}

/// Applies them, where they differ from what is in effect. Cheap enough for
/// every frame. `content_size` goes before the `content_*` cvars when given.
pub fn apply(cvars: *const core.CvarRegistry, window: *platform.Window, gfx: *renderer.Renderer, content_size: ?renderer.scaling.Size) void {
    syncWindowMode(window, cvars);
    gfx.setScaling(if (content_size) |size| .{ .content_size = size, .mode = .fit } else scalingFromCvars(cvars));
    gfx.setVsync(cvars.boolean("render_vsync"));
    gfx.setDynamicLightsMax(@intCast(cvars.integer("render_dynamic_lights_max")));
    gfx.setGlassRefraction(cvars.boolean("render_glass_refraction"));
    gfx.setGlassSpectrumSamples(@intCast(cvars.integer("render_glass_spectrum_samples")));
    gfx.setReliefShadows(cvars.boolean("render_relief_shadows"));
    gfx.setSubsurfaceScattering(.{
        .blur = cvars.boolean("render_subsurface_blur"),
        .blur_samples = @intCast(cvars.integer("render_subsurface_blur_samples")),
        .transmission = cvars.boolean("render_subsurface_transmission"),
    });
    gfx.setGroundFogQuality(.{
        .steps = @intCast(cvars.integer("render_ground_fog_steps")),
        .half_resolution = cvars.boolean("render_ground_fog_half_resolution"),
    });
    gfx.setGlassDetail(glassDetailFromCvars(cvars));
    gfx.setTransparentLayersMax(@intCast(cvars.integer("render_transparent_layers_max")));
    gfx.setSunShadows(.{
        .enabled = cvars.boolean("render_sun_shadows"),
        .size = @intCast(cvars.integer("render_sun_shadow_size")),
        .filter = @intCast(cvars.integer("render_sun_shadow_filter")),
    });
    gfx.setLightShadows(.{
        .enabled = cvars.boolean("render_light_shadows"),
        .count = @intCast(cvars.integer("render_light_shadows_max")),
        .traced = cvars.boolean("render_ray_traced_light_shadows"),
        .size = @intCast(cvars.integer("render_light_shadow_size")),
        .filter = @intCast(cvars.integer("render_light_shadow_filter")),
    });
    gfx.setTracedGlass(cvars.boolean("render_ray_traced_glass"));
    gfx.setTracedReflections(.{
        .on = cvars.boolean("render_ray_traced_reflections"),
        .map = cvars.boolean("render_ray_traced_reflections_map"),
        .roughness_max = @floatCast(cvars.get("render_ray_traced_reflections_roughness_max").?.value.floating),
        .bounces = @intCast(cvars.integer("render_ray_traced_reflections_bounces")),
        .distance_max = @floatCast(cvars.get("render_ray_traced_reflections_distance_max").?.value.floating),
    });
    applyLook(cvars, gfx);
}

fn registerSubsurface(cvars: *core.CvarRegistry) core.CvarRegistry.Error!void {
    const defaults: renderer.SubsurfaceScattering = .{};
    _ = try cvars.register(.{
        .name = "render_subsurface_blur",
        .description = "Spread light under skin, wax, and the like, so shadows on them soften and redden; off only softens it around curves, which is cheaper",
        .flags = .initOne(.client),
        .default = .{ .boolean = defaults.blur },
    });
    _ = try cvars.register(.{
        .name = "render_subsurface_blur_samples",
        .description = "Pixels each way that render_subsurface_blur gathers light from, an even number counting as the next odd one; more is smoother close up",
        .flags = .initOne(.client),
        .default = .{ .integer = defaults.blur_samples },
        .min = renderer.SubsurfaceScattering.blur_samples_min,
        .max = renderer.SubsurfaceScattering.blur_samples_max,
    });
    _ = try cvars.register(.{
        .name = "render_subsurface_transmission",
        .description = "Let light from behind glow through thin skin, wax, and the like, such as ears; off is cheaper",
        .flags = .initOne(.client),
        .default = .{ .boolean = defaults.transmission },
    });
}

fn registerGroundFog(cvars: *core.CvarRegistry) core.CvarRegistry.Error!void {
    const defaults: renderer.GroundFogQuality = .{};
    _ = try cvars.register(.{
        .name = "render_ground_fog_steps",
        .description = "Steps ground fog is added up in along each view ray; fewer is faster and blurs thin wisps far away",
        .flags = .initOne(.client),
        .default = .{ .integer = defaults.steps },
        .min = renderer.GroundFogQuality.steps_min,
        .max = renderer.GroundFogQuality.steps_max,
    });
    _ = try cvars.register(.{
        .name = "render_ground_fog_half_resolution",
        .description = "Work ground fog out at half the pixels each way, and again in full along edges; off works it out at every pixel",
        .flags = .initOne(.client),
        .default = .{ .boolean = defaults.half_resolution },
    });
}

fn registerTracedReflections(cvars: *core.CvarRegistry) core.CvarRegistry.Error!void {
    const defaults: renderer.TracedReflections = .{};
    _ = try cvars.register(.{
        .name = "render_ray_traced_glass",
        .description = "On graphics cards with ray tracing, follow light through clear glass with rays, so that blocks, balls, and prisms are right from every side; slower. Off bends the picture on the screen, which breaks where that does not show what is behind",
        .flags = .initOne(.client),
        .default = .{ .boolean = false },
    });
    _ = try cvars.register(.{
        .name = "render_ray_traced_reflections",
        .description = "Let shiny surfaces mirror what moves, such as players and doors, and the map, on graphics cards with ray tracing; off mirrors only the room, as reflection probes captured it",
        .flags = .initOne(.client),
        .default = .{ .boolean = defaults.on },
    });
    _ = try cvars.register(.{
        .name = "render_ray_traced_reflections_map",
        .description = "Trace the map itself in reflections too, sharp and in its right place; off shows reflection probes' pictures of it behind what moves",
        .flags = .initOne(.client),
        .default = .{ .boolean = defaults.map },
    });
    _ = try cvars.register(.{
        .name = "render_ray_traced_reflections_roughness_max",
        .description = "Surfaces as rough as this or rougher mirror only reflection probes; the rest fades out from half of it",
        .flags = .initOne(.client),
        .default = .{ .floating = defaults.roughness_max },
        .min = 0,
        .max = 1,
    });
    _ = try cvars.register(.{
        .name = "render_ray_traced_reflections_bounces",
        .description = "How many things a reflection may show one in another; more is slower where shiny things mirror each other",
        .flags = .initOne(.client),
        .default = .{ .integer = defaults.bounces },
        .min = 1,
        .max = renderer.TracedReflections.bounces_limit,
    });
    _ = try cvars.register(.{
        .name = "render_ray_traced_reflections_distance_max",
        .description = "How far away mirrored things are still shown, m; they fade out over the last fifth",
        .flags = .initOne(.client),
        .default = .{ .floating = defaults.distance_max },
        .min = 1,
        .max = 200,
    });
}

fn registerSunShadows(cvars: *core.CvarRegistry) core.CvarRegistry.Error!void {
    const defaults: renderer.SunShadows = .{};
    _ = try cvars.register(.{
        .name = "render_sun_shadows",
        .description = "Draw the shadows of suns that cast them; off lights the map softly by those suns, without shadows, and costs nothing",
        .flags = .initOne(.client),
        .default = .{ .boolean = defaults.enabled },
    });
    _ = try cvars.register(.{
        .name = "render_sun_shadow_size",
        .description = "Pixels along each side of a sun's shadow maps; larger is sharper, and twice as large takes four times the memory",
        .flags = .initOne(.client),
        .default = .{ .integer = defaults.size },
        .min = 1024,
        .max = renderer.SunShadows.size_max,
        .step = 1024,
    });
    _ = try cvars.register(.{
        .name = "render_sun_shadow_filter",
        .description = "How soft the edges of suns' shadows are: 0 the sharpest and cheapest, 3 the softest",
        .flags = .initOne(.client),
        .default = .{ .integer = defaults.filter },
        .min = 0,
        .max = renderer.SunShadows.filter_max,
        .choices = &.{ "sharp", "slightly soft", "soft", "very soft" },
    });
}

fn registerLightShadows(cvars: *core.CvarRegistry) core.CvarRegistry.Error!void {
    const defaults: renderer.LightShadows = .{};
    _ = try cvars.register(.{
        .name = "render_light_shadows",
        .description = "Let walls and things stop the light of lamps, torches, and flashes; off is cheaper, and they shine through everything",
        .flags = .initOne(.client),
        .default = .{ .boolean = defaults.enabled },
    });
    _ = try cvars.register(.{
        .name = "render_light_shadows_max",
        .description = "Lights that cast shadows at once, the nearest first; past it lights fade out, so none shines through walls",
        .flags = .initOne(.client),
        .default = .{ .integer = defaults.count },
        .min = 1,
        .max = renderer.LightShadows.count_max,
    });
    _ = try cvars.register(.{
        .name = "render_ray_traced_light_shadows",
        .description = "On graphics cards with ray tracing, trace the shadows of lights on surfaces: sharp everywhere, for every light, and coloured by glass; slower, and fog still reads shadow maps",
        .flags = .initOne(.client),
        .default = .{ .boolean = defaults.traced },
    });
    _ = try cvars.register(.{
        .name = "render_light_shadow_size",
        .description = "Pixels along each side of a light's shadow maps; larger is sharper, and twice as large takes four times the memory",
        .flags = .initOne(.client),
        .default = .{ .integer = defaults.size },
        .min = 128,
        .max = renderer.LightShadows.size_max,
        .step = 128,
    });
    _ = try cvars.register(.{
        .name = "render_light_shadow_filter",
        .description = "How soft the edges of lights' shadows are: 0 the sharpest and cheapest, 3 the softest",
        .flags = .initOne(.client),
        .default = .{ .integer = defaults.filter },
        .min = 0,
        .max = renderer.LightShadows.filter_max,
        .choices = &.{ "sharp", "slightly soft", "soft", "very soft" },
    });
}

/// The parts glass gives up with distance, each with its cvars, and what
/// each cheaper way is, for their descriptions.
const glass_steps = [_]struct { name: []const u8, what: []const u8 }{
    .{ .name = "dispersion", .what = "Split light into colours in dispersive glass" },
    .{ .name = "trace", .what = "Follow light bent by glass to what it meets in full detail, instead of in a third of the steps" },
    .{ .name = "layers", .what = "Sort crossing or hollow glass layer by layer, instead of only as whole pieces" },
    .{ .name = "refraction", .what = "Bend and blur what is behind glass, instead of only tinting it" },
};

/// Most a glass detail distance may be, in metres.
const glass_detail_distance_max = 10000;

fn registerGlassDetail(cvars: *core.CvarRegistry) core.CvarRegistry.Error!void {
    _ = try cvars.register(.{
        .name = "render_glass_detail",
        .description = "Let distant glass give up its costliest parts where the difference cannot be seen, each at its own distance; off keeps them all at any distance",
        .flags = .initOne(.client),
        .default = .{ .boolean = true },
    });
    _ = try cvars.register(.{
        .name = "render_glass_detail_distance_multiplier",
        .description = "Multiplies every glass detail distance; higher keeps full detail farther, lower is cheaper",
        .flags = .initOne(.client),
        .default = .{ .floating = 1 },
        .min = 0,
        .max = 16,
    });
    const defaults: renderer.GlassDetail = .{};
    inline for (glass_steps) |step| {
        const default = @field(defaults, step.name);
        _ = try cvars.register(.{
            .name = "render_glass_" ++ step.name ++ "_drop",
            .description = step.what ++ " up close, and from what distance not: 0 never drops it, 1 drops it at once, 2 fades it out",
            .flags = .initOne(.client),
            .default = .{ .integer = @backingInt(default.mode) },
            .min = 0,
            .max = @backingInt(renderer.GlassDetail.Mode.fade),
            .choices = &.{ "never", "at once", "fading" },
        });
        _ = try cvars.register(.{
            .name = "render_glass_" ++ step.name ++ "_drop_distance",
            .description = "How far away glass keeps this full quality: render_glass_" ++ step.name ++ "_drop starts here, m, as seen unzoomed",
            .flags = .initOne(.client),
            .default = .{ .floating = default.distance },
            .min = 0,
            .max = glass_detail_distance_max,
        });
        _ = try cvars.register(.{
            .name = "render_glass_" ++ step.name ++ "_drop_fade_distance",
            .description = "How far past render_glass_" ++ step.name ++ "_drop_distance it takes to fade out, m",
            .flags = .initOne(.client),
            .default = .{ .floating = default.fade },
            .min = 0,
            .max = glass_detail_distance_max,
        });
    }
}

fn glassDetailFromCvars(cvars: *const core.CvarRegistry) renderer.GlassDetail {
    if (!cvars.boolean("render_glass_detail")) return .full;
    const multiplier: f32 = @floatCast(cvars.get("render_glass_detail_distance_multiplier").?.value.floating);
    var detail: renderer.GlassDetail = .{};
    inline for (glass_steps) |step| {
        const step_detail: renderer.GlassDetail.Step = .{
            // Range-checked by the cvar.
            .mode = @fromBackingInt(@intCast(cvars.integer("render_glass_" ++ step.name ++ "_drop"))),
            .distance = @floatCast(cvars.get("render_glass_" ++ step.name ++ "_drop_distance").?.value.floating),
            .fade = @floatCast(cvars.get("render_glass_" ++ step.name ++ "_drop_fade_distance").?.value.floating),
        };
        @field(detail, step.name) = step_detail.scaled(multiplier);
    }
    return detail;
}

/// Applies those for how the scene is shown.
pub fn applyLook(cvars: *const core.CvarRegistry, gfx: *renderer.Renderer) void {
    gfx.setLook(.{
        .tone_mapping = cvars.boolean("render_tone_mapping"),
        .bloom = cvars.boolean("render_bloom"),
        .bloom_strength = @floatCast(cvars.get("render_bloom_strength").?.value.floating),
    });
}

/// The window mode and size saved in `saved_config`, so the window opens in
/// them instead of first showing a default windowed frame. Defaults when
/// nothing is saved; a bad saved value keeps that cvar's default.
pub fn savedWindow(gpa: std.mem.Allocator, default: platform.Window.Config, saved_config: ?[]const u8) platform.Window.Config {
    const text = saved_config orelse return default;
    var cvars = core.CvarRegistry.init(gpa);
    defer cvars.deinit();
    var commands = core.CommandRegistry.init(gpa, &cvars);
    defer commands.deinit();
    registerWindowCvars(&cvars, default) catch return default;
    // Only the window cvars exist here, so every other line fails quietly.
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| commands.execute(line, &discard.writer);
    return .{
        .title = default.title,
        .mode = @fromBackingInt(@intCast(cvars.integer("window_mode"))), // range-checked by the cvar
        .width = @intCast(cvars.integer("window_width")),
        .height = @intCast(cvars.integer("window_height")),
    };
}

/// The cvars the window opens with, also read from the saved settings before the window exists.
fn registerWindowCvars(cvars: *core.CvarRegistry, default: platform.Window.Config) core.CvarRegistry.Error!void {
    _ = try cvars.register(.{
        .name = "window_mode",
        .description = "Window mode: 0 windowed, 1 borderless fullscreen, 2 exclusive fullscreen",
        .default = .{ .integer = @backingInt(default.mode) },
        .min = 0,
        .max = @backingInt(platform.Window.Mode.exclusive),
        .choices = &.{ "windowed", "borderless fullscreen", "exclusive fullscreen" },
    });
    _ = try cvars.register(.{
        .name = "window_width",
        .description = "Window width when windowed, in logical units",
        .default = .{ .integer = default.width },
        .min = min_window_size,
        .max = max_window_size,
    });
    _ = try cvars.register(.{
        .name = "window_height",
        .description = "Window height when windowed, in logical units",
        .default = .{ .integer = default.height },
        .min = min_window_size,
        .max = max_window_size,
    });
}

/// Applies `window_mode`, `window_width`, and `window_height` when they differ from
/// what the window was last asked for.
fn syncWindowMode(window: *platform.Window, cvars: *const core.CvarRegistry) void {
    const mode: platform.Window.Mode = @fromBackingInt(@intCast(cvars.integer("window_mode"))); // range-checked by the cvar
    const size: platform.Window.Size = .{
        .width = @intCast(cvars.integer("window_width")),
        .height = @intCast(cvars.integer("window_height")),
    };
    if (mode != window.mode or !std.meta.eql(size, window.windowed_size)) window.setMode(mode, size);
}

/// The scaling the `content_*` and `content_scale_*` cvars ask for.
fn scalingFromCvars(cvars: *const core.CvarRegistry) renderer.scaling.Scaling {
    const width: u32 = @intCast(cvars.integer("content_width"));
    const height: u32 = @intCast(cvars.integer("content_height"));
    // The enum casts are range-checked by the cvars.
    return .{
        .content_size = if (width == follow_window or height == follow_window) null else .{ .width = width, .height = height },
        .mode = @fromBackingInt(@intCast(cvars.integer("content_scale_mode"))),
        .resolution = @fromBackingInt(@intCast(cvars.integer("content_scale_resolution"))),
        .filter = @fromBackingInt(@intCast(cvars.integer("content_scale_filter"))),
    };
}

test "the window opens in the saved mode and size, and keeps defaults for bad or missing values" {
    const default_window: platform.Window.Config = .{ .title = "Test" };
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(default_window, savedWindow(gpa, default_window, null));
    const saved =
        \\# comment
        \\window_mode 1
        \\window_width 1600  # trailing comment
        \\window_height 99999
        \\bind w "+move_forward"
    ;
    const config = savedWindow(gpa, default_window, saved);
    try std.testing.expectEqual(platform.Window.Mode.borderless, config.mode);
    try std.testing.expectEqual(@as(u32, 1600), config.width);
    try std.testing.expectEqual(default_window.height, config.height);
}
