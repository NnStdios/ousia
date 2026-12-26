//! Converts a project's content with the engine's build tools. Build-time
//! only: `build.zig` uses it for the engine's own shaders, and a project
//! depending on this package gets one from `contentTools`.

const std = @import("std");
const engine_build = @import("../build.zig");

/// Paths given to its functions are relative to `project`'s root.
const ContentTools = @This();

/// The project whose content is built and installed.
project: *std.Build,
/// The engine package.
engine: *std.Build,

/// Built game data, inside the install prefix. `core.built_data` finds it
/// from the running program, with converted assets at their source paths.
pub const data_dir = "data";

/// SADIE II's human subject H12, covering every direction. CIPIC's subject 124
/// has nothing below -50 deg, and SADIE's D1 dummy head is 37 MB and slow to load.
const hrtf_files = [_][]const u8{"sadie_h12.sofa"};

/// What a source is converted into, and the packed file's extension.
pub const AssetKind = enum {
    /// glTF to `.oum`, with its textures in a folder named after it.
    model,
    /// glTF to `.oumap`, with its textures in a folder named after it.
    map,
    /// PNG or JPEG to `.ktx2`.
    texture,

    fn extension(kind: AssetKind) []const u8 {
        return switch (kind) {
            .model => ".oum",
            .map => ".oumap",
            .texture => ".ktx2",
        };
    }

    fn compiler(kind: AssetKind) engine_build.AssetCompiler {
        return switch (kind) {
            .model => .model,
            .map => .map,
            .texture => .texture,
        };
    }
};

/// Converts `source` and installs it under `data_dir` at its own path with
/// the packed extension (`maps/a.glb` -> `data/maps/a.oumap`).
pub fn installAsset(tools: ContentTools, kind: AssetKind, source: []const u8) void {
    const b = tools.project;
    switch (kind) {
        .model, .map => {
            const install = b.addInstallDirectory(.{
                .source_dir = tools.convertWithTextures(kind, source),
                .install_dir = .prefix,
                .install_subdir = b.fmt("{s}/{s}", .{ data_dir, std.fs.path.dirname(source) orelse "" }),
            });
            b.getInstallStep().dependOn(&install.step);
        },
        .texture => {
            const packed_path = b.fmt("{s}{s}", .{ withoutExtension(source), kind.extension() });
            tools.installFile(tools.convert(kind, source), packed_path);
        },
    }
}

/// Installs the sound `source` under `data_dir`: converted to Opus at
/// `opus_bitrate` kbit/s if given and it is FLAC or WAV, otherwise as it is.
/// Lossy sources stay as they are, as encoding them twice loses quality.
pub fn installSound(tools: ContentTools, source: []const u8, opus_bitrate: ?u32) void {
    const b = tools.project;
    const extension = std.fs.path.extension(source);
    const lossless = std.mem.eql(u8, extension, ".flac") or std.mem.eql(u8, extension, ".wav");
    if (opus_bitrate == null or !lossless) return tools.installFile(b.path(source), source);
    const run = tools.runAssetCompiler(.sound, source);
    run.addFileArg2(b.path(source), .{});
    const output = run.addOutputFileArg2(b.fmt("{s}.opus", .{std.fs.path.stem(source)}), .{});
    run.addArgs(&.{ "--bitrate", b.fmt("{d}", .{opus_bitrate.?}) });
    tools.installFile(output, b.fmt("{s}.opus", .{withoutExtension(source)}));
}

/// Installs the HRTFs spatial audio plays through (`audio_hrtf`) and their
/// licences, which must be shipped with them.
pub fn installHrtfs(tools: ContentTools) void {
    const b = tools.project;
    const steam_audio = tools.engine.dependency("steam_audio", .{});
    for (hrtf_files) |file| {
        tools.installFile(steam_audio.path(b.fmt("core/data/hrtf/{s}", .{file})), b.fmt("assets/hrtf/{s}", .{file}));
    }
    tools.installFile(tools.engine.path("assets/hrtf/LICENSES.md"), "assets/hrtf/LICENSES.md");
}

/// Compiles Slang sources, which may import modules beside them and the
/// engine's `ousia_quad` and `ousia_fullscreen` (for `Renderer.createShader`), and returns a module
/// exposing each one's SPIR-V under its file name without `.slang`, as a
/// 4-byte-aligned array, as Vulkan requires.
pub fn addShaders(tools: ContentTools, sources: []const []const u8) *std.Build.Module {
    return tools.compileShaders(sources, &.{.whole}, null);
}

/// How many overlays a game can have. Must match `Overlay.max` in `src/renderer/Overlay.zig`.
const overlays_max = 8;
/// The specialization constant switching the first overlay on, with the others after
/// it. Must match `src/renderer/vulkan/Pipeline.zig`.
const first_overlay_constant = 8;

/// A game's layers over all surfaces, by `addOverlays`.
pub const Overlays = struct {
    /// For `renderer.Overlay.Shaders`: `material_surface`, `material_surface_traced`, and `raised_surface`.
    module: *std.Build.Module,
    /// Where surface shaders import them from.
    folders: [2]std.Build.LazyPath,
};

/// Compiles the overlays `<folder>/<name>.slang`, each defining `IOverlay` in
/// `ousia_surface.slang` with its name in PascalCase, to be laid over surfaces
/// in this order, the first at the bottom. Give them to `addSurfaceShaders`
/// too, so that they show on the game's own shaders.
pub fn addOverlays(tools: ContentTools, folder: []const u8, names: []const []const u8) Overlays {
    const b = tools.project;
    if (names.len > overlays_max) std.debug.panic("{d} overlays, but at most {d} fit", .{ names.len, overlays_max });
    var imports: []const u8 = "import ousia_surface;\n";
    var constants: []const u8 = "";
    var body: []const u8 = "";
    var raises: []const u8 = "";
    var indices: []const u8 = "";
    for (names, 0..) |name, i| {
        imports = b.fmt("{s}import {s};\n", .{ imports, name });
        constants = b.fmt("{s}[vk::constant_id({d})]\nconst bool {s}_on = false;\n", .{ constants, first_overlay_constant + i, name });
        body = b.fmt("{s}    if ({s}_on)\n        overlaid<{s}, R>(input, {d}, surface);\n", .{ body, name, pascalCase(b, name), i });
        raises = b.fmt("{s}    if ({s}_on)\n        height += raised<{s}>(input, {d}, spacing);\n", .{ raises, name, pascalCase(b, name), i });
        indices = b.fmt("{s}public static const uint overlay_{s} = {d};\n", .{ indices, name, i });
    }
    const files = b.addWriteFiles();
    _ = files.add("overlay_names.slang", indices);
    _ = files.add("game_overlays.slang", b.fmt(
        "{s}\n{s}\npublic void applyOverlays<R : IReaction>(SurfaceInput input, inout Surface surface)\n{{\n{s}}}\n\npublic float raiseOverlays(SurfaceInput input, float spacing)\n{{\n    float height = 0.0;\n{s}    return height;\n}}\n",
        .{ imports, constants, body, raises },
    ));
    const folders = [_]std.Build.LazyPath{ files.getDirectory(), b.path(folder) };
    const of_engine: ContentTools = .{ .project = tools.engine, .engine = tools.engine };
    var shaders: ShaderSet = .init(of_engine, &folders);
    shaders.add("shaders/material_surface.slang", .surface);
    shaders.add("shaders/material_surface.slang", .surface_traced);
    shaders.add("shaders/raised_surface.slang", .whole);
    return .{
        .module = shaders.module(),
        .folders = folders,
    };
}

fn pascalCase(b: *std.Build, name: []const u8) []const u8 {
    const result = b.allocator.alloc(u8, name.len) catch @panic("OOM");
    var len: usize = 0;
    var starts_word = true;
    for (name) |byte| {
        if (byte != '_') {
            result[len] = if (starts_word) std.ascii.toUpper(byte) else byte;
            len += 1;
        }
        starts_word = byte == '_';
    }
    return result[0..len];
}

/// Like `addShaders` for shaders of kind `surface`: each defines `surface`,
/// as the engine's `ousia_surface.slang` describes. Each is there once more
/// with `_traced` after its name, for `renderer.Shader.Desc.traced_spirv`.
/// The game's `overlays`, if it has any, show on them.
pub fn addSurfaceShaders(tools: ContentTools, sources: []const []const u8, overlays: ?Overlays) *std.Build.Module {
    const folders = if (overlays) |of| b: {
        const copy = tools.project.allocator.dupe(std.Build.LazyPath, &of.folders) catch @panic("OOM");
        break :b copy;
    } else &.{};
    return tools.compileShaders(sources, &.{ .surface, .surface_traced }, folders);
}

/// How a Slang source is compiled.
const ShaderBuild = enum {
    /// With its own entry points.
    whole,
    /// As a `surface` function for the engine's.
    surface,
    /// As `surface`, for those that trace rays.
    surface_traced,

    fn flag(kind: ShaderBuild) ?[]const u8 {
        return switch (kind) {
            .whole => null,
            .surface => "--surface",
            .surface_traced => "--surface-traced",
        };
    }

    fn suffix(kind: ShaderBuild) []const u8 {
        return if (kind == .surface_traced) "_traced" else "";
    }
};

/// Each source once for each of `kinds`; see `ShaderSet.overlay_folders`.
fn compileShaders(tools: ContentTools, sources: []const []const u8, kinds: []const ShaderBuild, overlay_folders: ?[]const std.Build.LazyPath) *std.Build.Module {
    var shaders: ShaderSet = .init(tools, overlay_folders);
    for (sources) |source| for (kinds) |kind| shaders.add(source, kind);
    return shaders.module();
}

/// Shaders compiled into one module, each a constant of it.
const ShaderSet = struct {
    tools: ContentTools,
    /// Where surfaces import their overlays from, none when empty; null for what are no surfaces.
    overlay_folders: ?[]const std.Build.LazyPath,
    files: *std.Build.Step.WriteFile,
    root: []const u8 = "//! SPIR-V compiled at build time.\n",

    fn init(tools: ContentTools, overlay_folders: ?[]const std.Build.LazyPath) ShaderSet {
        return .{ .tools = tools, .overlay_folders = overlay_folders, .files = tools.project.addWriteFiles() };
    }

    fn add(set: *ShaderSet, source: []const u8, kind: ShaderBuild) void {
        const tools = set.tools;
        const b = tools.project;
        const name = b.fmt("{s}{s}", .{ std.fs.path.stem(source), kind.suffix() });
        const spv_name = b.fmt("{s}.spv", .{name});
        const compile = tools.runTool(engine_build.shaderCompiler(tools.engine), "shaderc", source);
        if (kind.flag()) |flag| compile.addArg(flag);
        compile.addFileArg2(b.path(source), .{});
        const spv = compile.addOutputFileArg2(spv_name, .{});
        _ = compile.addDepFileOutputArg2(b.fmt("{s}.d", .{name}), .{});
        compile.addDirectoryArg2(tools.engine.path("shaders"), .{});
        if (set.overlay_folders) |folders| {
            for (folders) |folder| compile.addDirectoryArg2(folder, .{});
            if (folders.len == 0) compile.addDirectoryArg2(tools.engine.path("shaders/no_overlays"), .{});
        }
        _ = set.files.addCopyFile(spv, spv_name);
        set.root = b.fmt(
            \\{s}
            \\/// `{s}`, every entry point in one SPIR-V module.
            \\pub const {s} align(4) = @embedFile("{s}").*;
            \\
        , .{ set.root, source, name, spv_name });
    }

    fn module(set: *ShaderSet) *std.Build.Module {
        return set.tools.project.createModule(.{ .root_source_file = set.files.add("root.zig", set.root) });
    }
};

/// Converts `source` and returns the packed file.
pub fn convert(tools: ContentTools, kind: AssetKind, source: []const u8) std.Build.LazyPath {
    const b = tools.project;
    const run = tools.runAssetCompiler(kind.compiler(), source);
    run.addFileArg2(b.path(source), .{});
    return run.addOutputFileArg2(b.fmt("{s}{s}", .{ std.fs.path.stem(source), kind.extension() }), .{});
}

/// Converts the model or map `source` and returns the folder
/// holding the packed file and its textures' `<name>/` folder.
pub fn convertWithTextures(tools: ContentTools, kind: AssetKind, source: []const u8) std.Build.LazyPath {
    const b = tools.project;
    const stem = std.fs.path.stem(source);
    const run = tools.runAssetCompiler(kind.compiler(), source);
    run.addFileArg2(b.path(source), .{});
    const output = run.addOutputDirectoryArg2(stem, .{});
    _ = run.addDepFileOutputArg2(b.fmt("{s}.d", .{stem}), .{});
    return output;
}

fn runAssetCompiler(tools: ContentTools, kind: engine_build.AssetCompiler, source: []const u8) *std.Build.Step.Run {
    return tools.runTool(engine_build.assetCompiler(tools.engine, kind), tools.project.fmt("assetc {t}", .{kind}), source);
}

/// A run of `program`, which is built on first use. When a package it is
/// built from is missing, the build starts over once that is fetched.
fn runTool(tools: ContentTools, program: engine_build.Error!std.Build.LazyPath, action: []const u8, source: []const u8) *std.Build.Step.Run {
    const path = program catch |err| switch (err) {
        error.LazyDependencyNeeded => tools.project.serializeConfigurationExiting(),
    };
    const run = std.Build.Step.Run.create(tools.project, tools.project.fmt("{s} {s}", .{ action, source }));
    run.addFileArg2(path, .{});
    return run;
}

fn installFile(tools: ContentTools, file: std.Build.LazyPath, path: []const u8) void {
    const b = tools.project;
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(file, .prefix, b.fmt("{s}/{s}", .{ data_dir, path })).step);
}

fn withoutExtension(path: []const u8) []const u8 {
    return path[0 .. path.len - std.fs.path.extension(path).len];
}
