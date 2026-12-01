const std = @import("std");
const ousia = @import("ousia");

/// The engine layers this imports; the rest are neither built nor fetched.
const layers = [_][]const u8{ "core", "tilemap", "renderer", "scene2d", "ui", "app", "app_audio" };

/// Builds and installs the game, and adds `run` and `test` steps.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const engine = b.dependency("ousia", .{
        .target = target,
        .optimize = optimize,
        .layers = @as([]const []const u8, &layers),
    });
    const content = ousia.contentTools(b, engine);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (layers) |layer| module.addImport(layer, engine.module(layer));
    module.addImport("shaders", content.addShaders(&.{"shaders/water.slang"}));
    const game = b.addExecutable(.{ .name = "game2d_example", .root_module = module });
    b.installArtifact(game);

    for ([_][]const u8{ "assets/garden.png", "assets/glow.png" }) |source| content.installAsset(.texture, source);
    for ([_][]const u8{ "assets/collect.flac", "assets/splash.flac", "assets/win.flac" }) |source| content.installSound(source, null);

    const run = b.addRunArtifact(game);
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run the game").dependOn(&run.step);
    const tests = b.addTest(.{ .root_module = module });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
