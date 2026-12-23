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
    return tools.compileShaders(sources, &.{.whole});
}

/// Like `addShaders` for shaders of kind `surface`: each defines `surface`,
/// as the engine's `ousia_surface.slang` describes. Each is there once more
/// with `_traced` after its name, for `renderer.Shader.Desc.traced_spirv`.
pub fn addSurfaceShaders(tools: ContentTools, sources: []const []const u8) *std.Build.Module {
    return tools.compileShaders(sources, &.{ .surface, .surface_traced });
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

/// Each source once for each of `kinds`.
fn compileShaders(tools: ContentTools, sources: []const []const u8, kinds: []const ShaderBuild) *std.Build.Module {
    const b = tools.project;
    const files = b.addWriteFiles();
    var root: []const u8 = "//! SPIR-V compiled at build time.\n";
    for (sources) |source| for (kinds) |kind| {
        const name = b.fmt("{s}{s}", .{ std.fs.path.stem(source), kind.suffix() });
        const spv_name = b.fmt("{s}.spv", .{name});
        const compile = tools.runTool(engine_build.shaderCompiler(tools.engine), "shaderc", source);
        if (kind.flag()) |flag| compile.addArg(flag);
        compile.addFileArg2(b.path(source), .{});
        const spv = compile.addOutputFileArg2(spv_name, .{});
        _ = compile.addDepFileOutputArg2(b.fmt("{s}.d", .{name}), .{});
        compile.addDirectoryArg2(tools.engine.path("shaders"), .{});
        _ = files.addCopyFile(spv, spv_name);
        root = b.fmt(
            \\{s}
            \\/// `{s}`, every entry point in one SPIR-V module.
            \\pub const {s} align(4) = @embedFile("{s}").*;
            \\
        , .{ root, source, name, spv_name });
    };
    return b.createModule(.{ .root_source_file = files.add("root.zig", root) });
}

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
