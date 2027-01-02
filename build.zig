const std = @import("std");
const Build = std.Build;

/// Converts and installs a project's content; see `contentTools`.
pub const ContentTools = @import("tools/ContentTools.zig");

/// What a layer's build needs; a missing package is fetched and the build runs again.
pub const Error = error{LazyDependencyNeeded};

/// One engine layer, a module a game can import and leave out.
const LayerSpec = struct {
    name: []const u8,
    /// The layers it may import; any other engine import fails to compile,
    /// because it is missing from the module's import table.
    below: []const []const u8 = &.{},
    /// Adds the libraries only this layer uses, fetched only when the layer is.
    wire: ?*const fn (Wiring, *Build.Module) Error!void = null,
};

// Ordered bottom-up: every name in `below` is already created when it is referenced.
const layers = [_]LayerSpec{
    .{ .name = "core", .wire = wireCore },
    .{ .name = "physics", .below = &.{"core"}, .wire = wirePhysics },
    .{ .name = "ecs" },
    .{ .name = "tilemap", .below = &.{"core"} },
    .{ .name = "animation", .below = &.{"core"} },
    .{ .name = "net", .below = &.{"core"} },
    .{ .name = "platform", .below = &.{"core"}, .wire = wirePlatform },
    .{ .name = "renderer", .below = &.{ "core", "platform" }, .wire = wireRenderer },
    .{ .name = "scene2d", .below = &.{ "core", "renderer", "tilemap" } },
    .{ .name = "ui", .below = &.{ "core", "renderer" }, .wire = wireUi },
    .{ .name = "app", .below = &.{ "core", "platform", "renderer", "ui" } },
    .{ .name = "audio", .below = &.{"core"}, .wire = wireAudio },
    .{ .name = "steam_audio", .below = &.{ "core", "audio" }, .wire = wireSteamAudio },
    .{ .name = "app_audio", .below = &.{ "core", "platform", "audio", "app" } },
    .{ .name = "vr", .below = &.{"core"}, .wire = wireVr },
    .{ .name = "app_vr", .below = &.{ "core", "renderer", "app", "vr" } },
};

/// What wiring a layer's libraries needs to know.
const Wiring = struct {
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    /// The layer modules made, indexed like `layers`.
    modules: []const ?*Build.Module,
    /// The Vulkan registry to use instead of the pinned one.
    vk_registry: ?Build.LazyPath,
    /// The most particles the renderer lets live at once.
    particles_limit: u32,

    /// Unoptimized, the UI's C libraries cost most of a debug frame and the audio ones eat
    /// into the audio thread's deadline; ReleaseSafe keeps their checks.
    fn cLibrariesOptimize(wiring: Wiring) std.builtin.OptimizeMode {
        return if (wiring.optimize == .debug) .safe else wiring.optimize;
    }

    fn layer(wiring: Wiring, name: []const u8) *Build.Module {
        return wiring.modules[layerIndex(name).?].?;
    }
};

/// The renderer's shaders, compiled to SPIR-V at build time; each reaches it
/// as `@import("shaders").<name>`.
const shader_sources = [_][]const u8{ "shaders/quad.slang", "shaders/mesh.slang", "shaders/skinned.slang", "shaders/world.slang", "shaders/mesh_traced.slang", "shaders/skinned_traced.slang", "shaders/world_traced.slang", "shaders/sprite.slang", "shaders/fullscreen.slang", "shaders/tone_map.slang", "shaders/cover.slang", "shaders/tunnel.slang", "shaders/panel.slang", "shaders/bloom_down.slang", "shaders/bloom_up.slang", "shaders/reflection_filter.slang", "shaders/glass_chain.slang", "shaders/sky.slang", "shaders/subsurface_blur.slang", "shaders/shadow.slang", "shaders/skinning.slang", "shaders/particle_simulate.slang", "shaders/particle_view.slang", "shaders/particle_sort.slang", "shaders/particle_sprite.slang", "shaders/ground_fog_sim.slang", "shaders/ground_fog_draw.slang", "shaders/loose_ground_sim.slang", "shaders/loose_ground_draw.slang", "shaders/hidden.slang" };

/// The sounds the audio tests decode.
const test_flac_source = "assets/test/test_tone.flac";
const test_opus_source = "assets/test/test_tone_opus.opus";

/// The texture the renderer's KTX2 tests decode.
const test_texture_source = "assets/test/checker.png";

/// The tools for `project`'s own content, from a project that depends on this
/// package as `engine`. What a tool is built from is fetched only once
/// something uses the tool.
pub fn contentTools(project: *Build, engine: *Build.Dependency) ContentTools {
    return .{ .project = project, .engine = engine.builder };
}

/// `particles_limit` unless a build sets it. It costs nothing by itself: room
/// is made for as many as `Renderer.setParticlesMax` asks for.
const particles_limit_default = 4_000_000;
/// The most the particle passes can take; `ParticlePool` checks it.
const particles_limit_max = 4_000_000;

/// Declares the engine's layers as modules, and when this is the project being
/// built, their tests. A game names the layers it imports in `layers`; the
/// rest are left out, and the packages only they use are never fetched.
pub fn build(b: *Build) Error!void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wanted = b.option([]const []const u8, "layers", "Layers to build, with those below them (default: all)");
    const vk_registry = b.option(
        Build.LazyPath,
        "vk_registry",
        "Vulkan registry (vk.xml) to generate bindings from (default: the pinned Vulkan-Headers)",
    );
    const particles_limit = b.option(u32, "particles_limit", b.fmt("Most particles a game may let live at once, 1 to {d} (default: {d})", .{ particles_limit_max, particles_limit_default })) orelse particles_limit_default;
    if (particles_limit == 0 or particles_limit > particles_limit_max) std.process.fatal("particles_limit must be 1 to {d}", .{particles_limit_max});
    const needed = neededLayers(wanted);

    var modules: [layers.len]?*Build.Module = @splat(null);
    for (layers, &modules, needed) |spec, *module, is_needed| {
        if (!is_needed) continue;
        module.* = b.addModule(spec.name, .{
            .root_source_file = b.path(b.fmt("src/{s}/root.zig", .{spec.name})),
            .target = target,
            .optimize = optimize,
        });
        for (spec.below) |name| module.*.?.addImport(name, modules[layerIndex(name).?].?);
    }
    const wiring: Wiring = .{ .b = b, .target = target, .optimize = optimize, .modules = &modules, .vk_registry = vk_registry, .particles_limit = particles_limit };
    // Every layer is asked for before giving up, so missing packages are fetched together.
    var result: Error!void = {};
    for (layers, modules) |spec, module| {
        const wire = spec.wire orelse continue;
        if (module) |layer_module| wire(wiring, layer_module) catch |err| {
            result = err;
        };
    }
    try result;
    // Another project importing a layer must not build the asset compilers for the layer's tests.
    if (b.isRoot()) try addTests(wiring);
}

/// Which of `layers` to build: those in `wanted`, or all if null, with every layer below them.
fn neededLayers(wanted: ?[]const []const u8) [layers.len]bool {
    const names = wanted orelse return @splat(true);
    var needed: [layers.len]bool = @splat(false);
    for (names) |name| {
        const index = layerIndex(name) orelse std.process.fatal("ousia has no layer named '{s}'", .{name});
        needed[index] = true;
    }
    var index = layers.len;
    while (index > 0) {
        index -= 1;
        if (!needed[index]) continue;
        for (layers[index].below) |name| needed[layerIndex(name).?] = true;
    }
    return needed;
}

fn layerIndex(name: []const u8) ?usize {
    for (layers, 0..) |spec, index| {
        if (std.mem.eql(u8, spec.name, name)) return index;
    }
    return null;
}

/// Runs every built layer's tests, and the tools' when their layers are built.
fn addTests(wiring: Wiring) Error!void {
    const b = wiring.b;
    const test_step = b.step("test", "Run unit tests");
    const content: ContentTools = .{ .project = b, .engine = b };
    if (wiring.modules[layerIndex("renderer").?]) |renderer| {
        // For `ktx2.zig`'s tests: a real texture, converted the way a game's are.
        renderer.addImport("test_texture", embedLazyFile(b, content.convert(.texture, test_texture_source), "test_texture.ktx2"));
        const shaderc = try addShaderCompiler(b);
        const shaderc_tests = b.addTest(.{ .root_module = shaderc.exe.root_module });
        test_step.dependOn(&shaderc.runTests(b, shaderc_tests).step);
        for (std.enums.values(AssetCompiler)) |kind| {
            const assetc = try addAssetCompiler(b, kind);
            test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = assetc.root_module })).step);
        }
        test_step.dependOn(&b.addRunArtifact(try addOpenPbrCheck(b)).step);
        test_step.dependOn(&b.addRunArtifact(try addParticleCheck(b)).step);
        test_step.dependOn(&b.addRunArtifact(try addSubsurfaceCheck(b)).step);
        test_step.dependOn(&b.addRunArtifact(try addReliefCheck(b)).step);
        test_step.dependOn(&b.addRunArtifact(try addGroundFogCheck(b)).step);
    }
    if (wiring.modules[layerIndex("audio").?]) |audio| {
        const test_flac = embedFile(b, test_flac_source);
        audio.addImport("test_flac", test_flac);
        audio.addImport("test_opus", embedFile(b, test_opus_source));
        const test_map = b.createModule(.{
            .root_source_file = b.path("src/audio/acoustic_test_map.zig"),
            .imports = &.{.{ .name = "core", .module = wiring.layer("core") }},
        });
        audio.addImport("acoustic_test_map", test_map);
        if (wiring.modules[layerIndex("steam_audio").?]) |steam_audio| {
            steam_audio.addImport("acoustic_test_map", test_map);
            steam_audio.addImport("test_flac", test_flac);
            const sofa = (try b.dependencyLazy("steam_audio", .{})).path("core/data/hrtf/cipic_124.sofa");
            steam_audio.addImport("test_sofa", embedLazyFile(b, sofa, "cipic_124.sofa"));
        }
    }
    for (wiring.modules) |module| {
        const layer_tests = b.addTest(.{ .root_module = module orelse continue });
        test_step.dependOn(&b.addRunArtifact(layer_tests).step);
    }
}

fn wireCore(wiring: Wiring, core: *Build.Module) Error!void {
    core.addImport("zmath", (try wiring.b.dependencyLazy("zmath", .{})).module("root"));
}

fn wirePhysics(wiring: Wiring, physics: *Build.Module) Error!void {
    physics.addImport("box3d", (try wiring.b.dependencyLazy("zig_box3d", .{
        .target = wiring.target,
        .optimize = wiring.optimize,
    })).module("box3d"));
}

fn wirePlatform(wiring: Wiring, platform: *Build.Module) Error!void {
    platform.addImport("sdl3", (try wiring.b.dependencyLazy("zig_sdl3", .{
        .target = wiring.target,
        .optimize = wiring.optimize,
        // Linux distributions ship SDL; elsewhere it is built from source.
        .system_sdl = wiring.target.result.os.tag == .linux,
    })).module("sdl3"));
}

fn wireRenderer(wiring: Wiring, renderer: *Build.Module) Error!void {
    const b = wiring.b;
    renderer.addImport("zpool", (try b.dependencyLazy("zpool", .{})).module("root"));
    renderer.linkLibrary(try basisLibrary(b, wiring.target, .transcoder));
    const registry = wiring.vk_registry orelse (try b.dependencyLazy("vulkan_headers", .{})).path("registry/vk.xml");
    renderer.addImport("vulkan", (try b.dependencyLazy("vulkan", .{ .registry = registry })).module("vulkan-zig"));
    const content: ContentTools = .{ .project = b, .engine = b };
    renderer.addImport("shaders", content.addShaders(&shader_sources));
    renderer.addImport("openpbr_data", try openPbrData(b));
    const options = b.addOptions();
    options.addOption(u32, "particles_limit", wiring.particles_limit);
    renderer.addOptions("build_options", options);
}

/// The sources of the tables `renderer/openpbr_tables.zig` parses, from Adobe's OpenPBR reference.
fn openPbrData(b: *Build) Error!*Build.Module {
    const reference = try b.dependencyLazy("openpbr_bsdf", .{});
    const files = b.addWriteFiles();
    _ = files.addCopyFile(reference.path("impl/data/openpbr_opaque_dielectric_energy_complement_data.h"), "coat.h");
    _ = files.addCopyFile(reference.path("impl/data/openpbr_ltc_data.h"), "fuzz.h");
    const root =
        \\//! Tables of Adobe's OpenPBR reference, as C initialisers, embedded at build time.
        \\pub const coat = @embedFile("coat.h");
        \\pub const fuzz = @embedFile("fuzz.h");
        \\
    ;
    return b.createModule(.{ .root_source_file = files.add("root.zig", root) });
}

fn wireUi(wiring: Wiring, ui: *Build.Module) Error!void {
    const b = wiring.b;
    const target = wiring.target;
    const optimize = wiring.cLibrariesOptimize();
    ui.addImport("zclay", (try b.dependencyLazy("zclay", .{ .target = target, .optimize = optimize })).module("zclay"));
    ui.addImport("freetype", try freetypeModule(b, target, optimize));
    ui.addImport("harfbuzz", try harfbuzzModule(b, target, optimize));
    ui.addImport("bundled_font", embedFile(b, bundled_font));
    // Only Linux finds system fonts through fontconfig; `ui` never imports it elsewhere.
    if (target.result.os.tag == .linux) ui.addImport("fontconfig", fontconfigModule(b, target, wiring.optimize));
}

/// OpenXR's C API, translated to Zig, and its loader, which finds the headset's
/// software. Both are the system's, as that software is; Linux distributions
/// name the package `openxr` or `libopenxr-dev`.
fn wireVr(wiring: Wiring, vr: *Build.Module) Error!void {
    const b = wiring.b;
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("src/vr/openxr_c.h"),
        .target = wiring.target,
        .optimize = wiring.optimize,
        .link_libc = true,
    });
    translate.addIncludePath((try b.dependencyLazy("vulkan_headers", .{})).path("include"));
    translate.linkSystemLibrary("openxr", .{});
    vr.addImport("openxr_c", translate.createModule());
}

fn wireAudio(wiring: Wiring, audio: *Build.Module) Error!void {
    const b = wiring.b;
    const options = .{ .target = wiring.target, .optimize = wiring.cLibrariesOptimize() };
    const zaudio = try b.dependencyLazy("zaudio", options);
    audio.addImport("zaudio", zaudio.module("root"));
    audio.linkLibrary(zaudio.artifact("miniaudio"));
    audio.link_libc = true;
    audio.addIncludePath(zaudio.path("libs/miniaudio"));
    audio.addCSourceFile(.{ .file = b.path("src/audio/owned_node.c"), .flags = &.{"-std=c99"} });
    // Leave its deep-plc, dred, and osce options unset; see UPSTREAM.md.
    audio.addImport("opus", (try b.dependencyLazy("opus", options)).module("opus"));
}

fn wireSteamAudio(wiring: Wiring, steam_audio: *Build.Module) Error!void {
    steam_audio.addImport("phonon", try steamAudioModule(wiring.b, wiring.target));
}

/// A program of `tools/assetc` that converts one kind of source; each is
/// built from, and fetches, only what its kind needs.
pub const AssetCompiler = enum { texture, sound, model, map };

/// The asset compiler for `kind` built for the host; made on first use.
pub fn assetCompiler(engine: *Build, kind: AssetCompiler) Error!Build.LazyPath {
    const name = engine.fmt("assetc_{t}", .{kind});
    if (engine.named_lazy_paths.get(name)) |path| return path;
    engine.addNamedLazyPath(name, (try addAssetCompiler(engine, kind)).getEmittedBin());
    return engine.named_lazy_paths.get(name).?;
}

/// `shaderc` built for the host and able to find Slang's libraries; made on first use.
pub fn shaderCompiler(engine: *Build) Error!Build.LazyPath {
    const name = "shaderc";
    if (engine.named_lazy_paths.get(name)) |path| return path;
    const compiler = try addShaderCompiler(engine);
    engine.addNamedLazyPath(name, compiler.program(engine, compiler.exe));
    return engine.named_lazy_paths.get(name).?;
}

/// One asset compiler, built for the host on a host build of `core` so it
/// runs on the build machine whatever the game's target; what it is built
/// from never reaches the game.
fn addAssetCompiler(b: *Build, kind: AssetCompiler) Error!*Build.Step.Compile {
    const host = b.graph.host;
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("tools/assetc/{t}_main.zig", .{kind})),
        .target = host,
        .optimize = .safe,
    });
    switch (kind) {
        .texture => try addImageCompiler(b, module),
        .sound => try addSoundCompiler(b, module),
        .model => try addModelCompiler(b, module, try hostCore(b)),
        .map => {
            const core = try hostCore(b);
            try addModelCompiler(b, module, core);
            module.linkLibrary(try tinybvhLibrary(b, host));
            module.addImport("xatlas", try xatlasModule(b, host));
            // The bake shares the game's code, so what it writes is what the game reads.
            module.addImport("steam_audio_probes", b.createModule(.{
                .root_source_file = b.path("src/steam_audio/SteamAudioProbes.zig"),
                .target = host,
                .optimize = .safe,
                .imports = &.{
                    .{ .name = "core", .module = core },
                    .{ .name = "phonon", .module = try steamAudioModule(b, host) },
                },
            }));
        },
    }
    return b.addExecutable(.{ .name = b.fmt("assetc_{t}", .{kind}), .root_module = module });
}

fn hostCore(b: *Build) Error!*Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = b.graph.host,
        .optimize = .safe,
        .imports = &.{.{ .name = "zmath", .module = (try b.dependencyLazy("zmath", .{})).module("root") }},
    });
}

/// What decoding images and encoding textures needs.
fn addImageCompiler(b: *Build, module: *Build.Module) Error!void {
    const host = b.graph.host;
    module.addImport("zstbi", (try b.dependencyLazy("zstbi", .{ .target = host, .optimize = .fast })).module("root"));
    module.linkLibrary(try basisLibrary(b, host, .encoder));
}

/// What decoding sounds and encoding Opus needs.
fn addSoundCompiler(b: *Build, module: *Build.Module) Error!void {
    const host = b.graph.host;
    const zaudio = try b.dependencyLazy("zaudio", .{ .target = host, .optimize = .fast });
    module.addImport("zaudio", zaudio.module("root"));
    module.linkLibrary(zaudio.artifact("miniaudio"));
    // Leave its deep-plc, dred, and osce options unset; see UPSTREAM.md.
    module.addImport("opus", (try b.dependencyLazy("opus", .{ .target = host, .optimize = .fast })).module("opus"));
    // For the tests: the file reader the game uses, and a real source.
    module.addImport("ogg_opus", b.createModule(.{ .root_source_file = b.path("src/audio/OggOpus.zig"), .target = host, .optimize = .safe }));
    module.addImport("test_flac", embedFile(b, test_flac_source));
}

/// What reading glTF and converting its textures needs.
fn addModelCompiler(b: *Build, module: *Build.Module, core: *Build.Module) Error!void {
    const zmesh = try b.dependencyLazy("zmesh", .{ .target = b.graph.host, .optimize = .fast });
    module.addImport("core", core);
    module.addImport("zmesh", zmesh.module("root"));
    module.linkLibrary(zmesh.artifact("zmesh"));
    try addImageCompiler(b, module);
}

/// tinybvh behind `tools/assetc/bvh_shim.cpp`, for the lightmap baker.
/// Always optimized, like Basis; its SIMD kernels follow the host CPU.
fn tinybvhLibrary(b: *Build, target: Build.ResolvedTarget) Error!*Build.Step.Compile {
    const library = b.addLibrary(.{
        .name = "tinybvh",
        .root_module = b.createModule(.{ .target = target, .optimize = .fast, .link_libcpp = true }),
    });
    library.root_module.addIncludePath((try b.dependencyLazy("tinybvh", .{})).path(""));
    library.root_module.addCSourceFile(.{
        .file = b.path("tools/assetc/bvh_shim.cpp"),
        // Fusing multiply-adds rounds a shared edge differently in its two
        // triangles, so rays slip between them: the watertight test needs them apart.
        .flags = &.{ "-std=c++17", "-fno-sanitize=undefined", "-ffp-contract=off", "-Wno-#warnings" },
    });
    return library;
}

/// xatlas (lightmap charts and atlas packing) built from source with its
/// C API, translated to Zig. Always optimized.
fn xatlasModule(b: *Build, target: Build.ResolvedTarget) Error!*Build.Module {
    const source = (try b.dependencyLazy("xatlas", .{})).path("source/xatlas");
    const library = b.addLibrary(.{
        .name = "xatlas",
        .root_module = b.createModule(.{ .target = target, .optimize = .fast, .link_libcpp = true }),
    });
    library.root_module.addCMacro("XATLAS_C_API", "1");
    library.root_module.addCSourceFile(.{ .file = source.path(b, "xatlas.cpp"), .flags = &.{ "-std=c++11", "-fno-sanitize=undefined" } });
    const translate = b.addTranslateC(.{
        .root_source_file = source.path(b, "xatlas_c.h"),
        .target = target,
        .optimize = .fast,
        .link_libc = true,
    });
    const module = translate.createModule();
    module.linkLibrary(library);
    return module;
}

/// Steam Audio's `core` sources. Everything in its CMake list but the proprietary
/// IPP, the Apple-only vDSP, the unused FFTS, and the AVX `float8_` paths, which
/// it can only run under IPP, so they would gain nothing here.
const steam_audio_sources = [_][]const u8{
    "air_absorption.cpp",
    "ambisonics_binaural_effect.cpp",
    "ambisonics_decode_effect.cpp",
    "ambisonics_encode_effect.cpp",
    "ambisonics_panning_effect.cpp",
    "ambisonics_rotate_effect.cpp",
    "api_advanced_simulation.cpp",
    "api_ambisonics_binaural_effect.cpp",
    "api_ambisonics_decode_effect.cpp",
    "api_ambisonics_encode_effect.cpp",
    "api_ambisonics_panning_effect.cpp",
    "api_ambisonics_rotate_effect.cpp",
    "api_audio_buffer.cpp",
    "api_baking.cpp",
    "api_binaural_effect.cpp",
    "api_context.cpp",
    "api_direct_effect.cpp",
    "api_embree_device.cpp",
    "api_energy_field.cpp",
    "api_geometry.cpp",
    "api_hrtf.cpp",
    "api_impulse_response.cpp",
    "api_indirect_effect.cpp",
    "api_opencl_device.cpp",
    "api_panning_effect.cpp",
    "api_path_effect.cpp",
    "api_probes.cpp",
    "api_radeonrays_device.cpp",
    "api_reconstructor.cpp",
    "api_scene.cpp",
    "api_serialized_object.cpp",
    "api_simulator.cpp",
    "api_tan_device.cpp",
    "api_validation_layer.cpp",
    "api_virtual_surround_effect.cpp",
    "array_math.cpp",
    "audio_buffer.cpp",
    "baked_reflection_data.cpp",
    "baked_reflection_simulator.cpp",
    "bands.cpp",
    "binaural_effect.cpp",
    "bvh.cpp",
    "context.cpp",
    "custom_scene.cpp",
    "delay.cpp",
    "delay_effect.cpp",
    "deviation.cpp",
    "direct_effect.cpp",
    "directivity.cpp",
    "direct_simulator.cpp",
    "distance_attenuation.cpp",
    "energy_field.cpp",
    "energy_field_factory.cpp",
    "eq_effect.cpp",
    "gain_effect.cpp",
    "hrtf.cpp",
    "hrtf_database.cpp",
    "hrtf_map.cpp",
    "hrtf_map_factory.cpp",
    "hybrid_reverb_effect.cpp",
    "hybrid_reverb_estimator.cpp",
    "iir.cpp",
    "impulse_response.cpp",
    "impulse_response_factory.cpp",
    "indirect_effect.cpp",
    "instanced_mesh.cpp",
    "job_graph.cpp",
    "library.cpp",
    "log.cpp",
    "math_functions.cpp",
    "memory_allocator.cpp",
    "mesh.cpp",
    "null_profiler.cpp",
    "overlap_add_convolution_effect.cpp",
    "overlap_save_convolution_effect.cpp",
    "panning_effect.cpp",
    "path_data.cpp",
    "path_effect.cpp",
    "path_finder.cpp",
    "path_simulator.cpp",
    "path_visibility.cpp",
    "pffft_fft.cpp",
    "probe_batch.cpp",
    "probe_generator.cpp",
    "probe_manager.cpp",
    "probe_tree.cpp",
    "profiler.cpp",
    "ray.cpp",
    "reconstructor.cpp",
    "reconstructor_factory.cpp",
    "reflection_baker.cpp",
    "reflection_simulator.cpp",
    "reflection_simulator_factory.cpp",
    "reverb_effect.cpp",
    "reverb_estimator.cpp",
    "sampling.cpp",
    "scene.cpp",
    "scene_factory.cpp",
    "serialized_object.cpp",
    "sh.cpp",
    "simulation_data.cpp",
    "simulation_manager.cpp",
    "sofa_hrtf_map.cpp",
    "speaker_layout.cpp",
    "static_mesh.cpp",
    "thread_pool.cpp",
    "virtual_surround_effect.cpp",
    "window_function.cpp",
    "sh/spherical_harmonics.cc",
};

/// The parts of libmysofa that read a SOFA file.
const mysofa_sources = [_][]const u8{
    "hrtf/reader.c",
    "hdf/superblock.c",
    "hdf/dataobject.c",
    "hdf/btree.c",
    "hdf/fractalhead.c",
    "hdf/gunzip.c",
    "hdf/gcol.c",
    "hrtf/check.c",
    "hrtf/spherical.c",
    "hrtf/lookup.c",
    "hrtf/tools.c",
    "hrtf/kdtree.c",
    "hrtf/neighbors.c",
    "hrtf/interpolate.c",
    "hrtf/resample.c",
    "hrtf/loudness.c",
    "hrtf/minphase.c",
    "hrtf/easy.c",
    "hrtf/cache.c",
    "resampler/speex_resampler.c",
};

/// Steam Audio with PFFFT, libmysofa, and zlib, built from source with its C API
/// translated to Zig. Always ReleaseFast with no sanitizers, even in Debug: it
/// runs about 30 times slower otherwise, and UBSan stops on its code.
fn steamAudioModule(b: *Build, target: Build.ResolvedTarget) Error!*Build.Module {
    const steam_audio = try b.dependencyLazy("steam_audio", .{});
    const source = steam_audio.path("core/src/core");
    const pffft = (try b.dependencyLazy("pffft", .{})).path("");
    const mysofa = (try b.dependencyLazy("libmysofa", .{})).path("src");
    const zlib = try b.dependencyLazy("zlib", .{ .target = target, .optimize = .ReleaseFast });
    const headers = b.addWriteFiles();
    _ = headers.add("phonon_version.h", steam_audio_version_header);
    _ = headers.add("config.h", "#define CMAKE_INSTALL_PREFIX \"\"\n#define CPACK_PACKAGE_VERSION_MAJOR 1\n#define CPACK_PACKAGE_VERSION_MINOR 3\n#define CPACK_PACKAGE_VERSION_PATCH 3\n");
    _ = headers.add("mysofa_export.h", "#define MYSOFA_EXPORT\n");

    const module = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true, .link_libcpp = true, .sanitize_c = .off });
    for ([_]Build.LazyPath{
        source,
        source.path(b, "sh"),
        headers.getDirectory(),
        b.path("src/steam_audio/phonon_schemas"),
        (try b.dependencyLazy("flatbuffers", .{})).path("include"),
        pffft,
        mysofa.path(b, "hrtf"),
    }) |include| module.addIncludePath(include);
    module.linkLibrary(zlib.artifact("z"));
    module.addCSourceFiles(.{
        .root = source,
        .files = &steam_audio_sources,
        .flags = &.{ "-std=c++17", "-include", steam_audio.builder.root.joinString(b.allocator, "core/src/core/pch.h") catch @panic("OOM"), "-DSTEAMAUDIO_BUILDING_CORE", "-DNDEBUG", "-fno-sanitize=undefined" },
    });
    module.addCSourceFiles(.{ .root = pffft, .files = &.{ "pffft.c", "pffft_common.c" }, .flags = &.{ "-D_USE_MATH_DEFINES", "-D_GNU_SOURCE", "-DNDEBUG" } });
    module.addCSourceFiles(.{ .root = mysofa, .files = &mysofa_sources, .flags = &.{ "-std=c99", "-D_GNU_SOURCE", "-DNDEBUG", "-DHAVE_STDARG_H", "-DHAVE_UNISTD_H" } });
    if (target.result.os.tag == .windows) module.addCMacro("UNICODE", "1");
    const library = b.addLibrary(.{ .name = "phonon", .root_module = module });

    const translate = b.addTranslateC(.{
        .root_source_file = source.path(b, "phonon.h"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    translate.addIncludePath(headers.getDirectory());
    const translated = translate.createModule();
    translated.linkLibrary(library);
    return translated;
}

const steam_audio_version_header =
    \\#define STEAMAUDIO_VERSION_MAJOR 4
    \\#define STEAMAUDIO_VERSION_MINOR 8
    \\#define STEAMAUDIO_VERSION_PATCH 1
    \\#define STEAMAUDIO_VERSION (((IPLuint32)(STEAMAUDIO_VERSION_MAJOR) << 16) | ((IPLuint32)(STEAMAUDIO_VERSION_MINOR) << 8) | ((IPLuint32)(STEAMAUDIO_VERSION_PATCH)))
    \\
;

/// Which half of Basis Universal to build.
const BasisPart = enum {
    /// The whole encoder (it includes the transcoder), behind `tools/assetc/basis_shim.cpp`.
    encoder,
    /// Only the transcoder, behind `src/renderer/basis_shim.cpp`.
    transcoder,
};

/// Basis Universal built from source with its bundled Zstandard, always
/// optimized: it is C++ we never debug, and Debug C++ is many times slower.
fn basisLibrary(b: *Build, target: Build.ResolvedTarget, part: BasisPart) Error!*Build.Step.Compile {
    const source = try b.dependencyLazy("basis_universal", .{});
    const library = b.addLibrary(.{
        .name = b.fmt("basis_{t}", .{part}),
        .root_module = b.createModule(.{ .target = target, .optimize = .fast, .link_libcpp = true }),
    });
    const module = library.root_module;
    module.addIncludePath(source.path(""));
    const sse = target.result.cpu.arch == .x86_64 and target.result.cpu.has(.x86, .sse4_1);
    module.addCMacro("BASISU_SUPPORT_SSE", if (sse) "1" else "0");
    module.addCMacro("BASISU_SUPPORT_OPENCL", "0");
    module.addCMacro("BASISU_SUPPORT_ASTCENC", "0");
    module.addCMacro("BASISU_USE_WUFFS_LDR_LOADER", "1");
    module.addCMacro("BASISU_DISABLE_ANDROID_ASTC_DECOMP", "0");
    const flags: []const []const u8 = if (sse)
        &.{ "-std=c++17", "-fno-strict-aliasing", "-fno-sanitize=undefined", "-msse4.1" }
    else
        &.{ "-std=c++17", "-fno-strict-aliasing", "-fno-sanitize=undefined" };
    const c_flags: []const []const u8 = &.{"-fno-sanitize=undefined"};
    switch (part) {
        .encoder => {
            module.addCSourceFile(.{ .file = b.path("tools/assetc/basis_shim.cpp"), .flags = flags });
            module.addCSourceFiles(.{ .root = source.path(""), .files = &basis_encoder_sources, .flags = flags });
            module.addCSourceFile(.{ .file = source.path("zstd/zstd.c"), .flags = c_flags });
        },
        .transcoder => {
            module.addCSourceFile(.{ .file = b.path("src/renderer/basis_shim.cpp"), .flags = flags });
            module.addCSourceFile(.{ .file = source.path("transcoder/basisu_transcoder.cpp"), .flags = flags });
            module.addCSourceFile(.{ .file = source.path("zstd/zstddeclib.c"), .flags = c_flags });
        },
    }
    return library;
}

/// Basis Universal's encoder library, as its CMakeLists.txt lists it.
const basis_encoder_sources = [_][]const u8{
    "encoder/basisu_backend.cpp",
    "encoder/basisu_basis_file.cpp",
    "encoder/basisu_comp.cpp",
    "encoder/basisu_enc.cpp",
    "encoder/basisu_etc.cpp",
    "encoder/basisu_frontend.cpp",
    "encoder/basisu_gpu_texture.cpp",
    "encoder/basisu_pvrtc1_4.cpp",
    "encoder/basisu_resampler.cpp",
    "encoder/basisu_resample_filters.cpp",
    "encoder/basisu_ssim.cpp",
    "encoder/basisu_uastc_enc.cpp",
    "encoder/basisu_bc7e_scalar.cpp",
    "encoder/basisu_dds_export.cpp",
    "encoder/basisu_bc7enc.cpp",
    "encoder/jpgd.cpp",
    "encoder/basisu_kernels_sse.cpp",
    "encoder/basisu_bc15_spmd.cpp",
    "encoder/basisu_bc15_spmd_sse.cpp",
    "encoder/basisu_opencl.cpp",
    "encoder/pvpngreader.cpp",
    "encoder/3rdparty/basisu_wuffs.cpp",
    "encoder/3rdparty/android_astc_decomp.cpp",
    "encoder/basisu_uastc_hdr_4x4_enc.cpp",
    "encoder/basisu_astc_hdr_6x6_enc.cpp",
    "encoder/basisu_astc_hdr_common.cpp",
    "encoder/basisu_astc_ldr_common.cpp",
    "encoder/basisu_astc_ldr_encode.cpp",
    "encoder/basisu_astc_ldr_fencode.cpp",
    "encoder/basisu_xbc7_encode.cpp",
    "encoder/basisu_tinyexr.cpp",
    "transcoder/basisu_transcoder.cpp",
};

/// The build-time Slang compiler (`tools/shaderc`). It runs on the build
/// machine, so it is built for the host whatever the game's target.
const ShaderCompiler = struct {
    exe: *Build.Step.Compile,
    /// Slang's shared libraries, which programs linking Slang load at startup.
    slang_runtime_dir: Build.LazyPath,

    /// `artifact`, a host program linking Slang, where it can be run. Windows
    /// has no rpath but finds DLLs beside the program first, so there it is a
    /// copy of `artifact` placed next to Slang's DLLs.
    fn program(compiler: ShaderCompiler, b: *Build, artifact: *Build.Step.Compile) Build.LazyPath {
        if (b.graph.host.result.os.tag != .windows) return artifact.getEmittedBin();
        const bundle = b.addWriteFiles();
        _ = bundle.addCopyDirectory(compiler.slang_runtime_dir, "", .{ .include_extensions = &.{".dll"} });
        return bundle.addCopyFile(artifact.getEmittedBin(), artifact.out_filename);
    }

    fn runTests(compiler: ShaderCompiler, b: *Build, tests: *Build.Step.Compile) *Build.Step.Run {
        if (b.graph.host.result.os.tag != .windows) return b.addRunArtifact(tests);
        const run = Build.Step.Run.create(b, "run shaderc tests");
        run.addFileArg2(compiler.program(b, tests), .{});
        return run;
    }
};

fn addShaderCompiler(b: *Build) Error!ShaderCompiler {
    const host = b.graph.host;
    const zslang = try b.dependencyLazy("zslang", .{ .target = host, .optimize = .safe });
    return .{
        .exe = b.addExecutable(.{
            .name = "shaderc",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/shaderc/main.zig"),
                .target = host,
                .optimize = .safe,
                .imports = &.{.{ .name = "slang", .module = zslang.module("slang") }},
            }),
        }),
        .slang_runtime_dir = zslang.namedLazyPath("slang-runtime-dir"),
    };
}

/// The tests of `tools/openpbr_check`: the scene shaders' OpenPBR, compiled
/// to C++, against Adobe's reference, for the build machine.
fn addOpenPbrCheck(b: *Build) Error!*Build.Step.Compile {
    const reference = try b.dependencyLazy("openpbr_bsdf", .{});
    const module = try shaderCheckModule(b, "openpbr_check", reference.path(""));
    const tables = b.createModule(.{ .root_source_file = b.path("src/renderer/openpbr_tables.zig") });
    tables.addImport("openpbr_data", try openPbrData(b));
    module.addImport("openpbr_tables", tables);
    return b.addTest(.{ .root_module = module });
}

/// The tests of `tools/particle_check`: the particle shaders' maths,
/// compiled to C++, for the build machine.
fn addParticleCheck(b: *Build) Error!*Build.Step.Compile {
    const module = try shaderCheckModule(b, "particle_check", b.path("shaders"));
    const core = try hostCore(b);
    module.addImport("core", core);
    module.addImport("CollisionGrid", b.createModule(.{
        .root_source_file = b.path("src/renderer/CollisionGrid.zig"),
        .imports = &.{.{ .name = "core", .module = core }},
    }));
    return b.addTest(.{ .root_module = module });
}

/// The tests of `tools/subsurface_check`: how light spreads under a
/// subsurface, compiled to C++, for the build machine.
fn addSubsurfaceCheck(b: *Build) Error!*Build.Step.Compile {
    return b.addTest(.{ .root_module = try shaderCheckModule(b, "subsurface_check", b.path("shaders")) });
}

/// The tests of `tools/relief_check`: how horizons are read, compiled to C++,
/// for the build machine.
fn addReliefCheck(b: *Build) Error!*Build.Step.Compile {
    return b.addTest(.{ .root_module = try shaderCheckModule(b, "relief_check", b.path("shaders")) });
}

/// The tests of `tools/ground_fog_check`: what ground fog hides along a ray,
/// compiled to C++, for the build machine.
fn addGroundFogCheck(b: *Build) Error!*Build.Step.Compile {
    return b.addTest(.{ .root_module = try shaderCheckModule(b, "ground_fog_check", b.path("shaders")) });
}

/// `tools/<name>/<name>.zig` with `<name>.slang` beside it, compiled to C++
/// and included by its `runner.cpp`. The shader's `#include`s are also
/// looked for in `include`.
fn shaderCheckModule(b: *Build, name: []const u8, include: Build.LazyPath) Error!*Build.Module {
    const compile = Build.Step.Run.create(b, b.fmt("shaderc --cpp {s}", .{name}));
    compile.addFileArg2(try shaderCompiler(b), .{});
    compile.addArg("--cpp");
    compile.addDirectoryArg2(include, .{});
    compile.addFileArg2(b.path(b.fmt("tools/{0s}/{0s}.slang", .{name})), .{});
    const cpp = compile.addOutputFileArg2(b.fmt("{s}.cpp", .{name}), .{});
    _ = compile.addDepFileOutputArg2(b.fmt("{s}.d", .{name}), .{});
    compile.addDirectoryArg2(b.path("shaders"), .{});
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("tools/{0s}/{0s}.zig", .{name})),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .link_libcpp = true,
    });
    module.addIncludePath(cpp.dirname());
    module.addCSourceFile(.{ .file = b.path(b.fmt("tools/{s}/runner.cpp", .{name})), .flags = &.{ "-std=c++17", "-w" } });
    return module;
}

/// The fallback font built into `ui`, so text works with no files
/// on disk. Its licence is `assets/fonts/OFL.txt`.
const bundled_font = "assets/fonts/MapleMonoNormal-NFP-Regular.ttf";

/// A module whose `data` is the bytes of `path`, embedded at build time.
fn embedFile(b: *Build, path: []const u8) *Build.Module {
    return embedLazyFile(b, b.path(path), std.fs.path.basename(path));
}

/// A module whose `data` is the bytes of `file` (a source or generated
/// file), embedded at build time under `name`.
fn embedLazyFile(b: *Build, file: Build.LazyPath, name: []const u8) *Build.Module {
    const files = b.addWriteFiles();
    _ = files.addCopyFile(file, name);
    const root = b.fmt(
        \\//! `{s}`, embedded at build time.
        \\pub const data = @embedFile("{s}");
        \\
    , .{ name, name });
    return b.createModule(.{ .root_source_file = files.add("root.zig", root) });
}

/// FreeType built from source as a static library, with its C API
/// translated to Zig. Built the same way on every OS, so no system copy.
/// Always ReleaseFast, so its zlib is the one Steam Audio links: two copies
/// break incremental linking with duplicate symbols.
fn freetypeModule(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Error!*Build.Module {
    const library = (try b.dependencyLazy("freetype", .{ .target = target, .optimize = .ReleaseFast })).artifact("freetype");
    const translate = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("freetype_c.h",
            \\#include <ft2build.h>
            \\#include FT_FREETYPE_H
            \\
        ),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    translate.addIncludePath(library.getEmittedIncludeTree());
    const module = translate.createModule();
    module.linkLibrary(library);
    return module;
}

/// HarfBuzz built from source as a static library, with its C API
/// translated to Zig. Its FreeType integration is off: it reads fonts with
/// its own OpenType loader, so it never builds a second FreeType of its own.
fn harfbuzzModule(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Error!*Build.Module {
    const library = (try b.dependencyLazy("harfbuzz", .{
        .target = target,
        .optimize = optimize,
        .@"enable-freetype" = false,
    })).artifact("harfbuzz");
    const translate = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("harfbuzz_c.h", "#include <hb.h>\n"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    translate.addIncludePath(library.getEmittedIncludeTree());
    const module = translate.createModule();
    module.linkLibrary(library);
    return module;
}

/// The system's fontconfig, with its C API translated to Zig. Every Linux
/// desktop ships it and its configuration, so it is never built from source.
fn fontconfigModule(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *Build.Module {
    const translate = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("fontconfig_c.h", "#include <fontconfig/fontconfig.h>\n"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    translate.linkSystemLibrary("fontconfig", .{});
    return translate.createModule();
}
