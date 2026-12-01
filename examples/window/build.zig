const std = @import("std");
const ousia = @import("ousia");

/// The engine layers this imports; the rest are neither built nor fetched.
const layers = [_][]const u8{ "core", "platform", "renderer" };

/// Builds and installs the example, and adds a `run` step for it.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const engine = b.dependency("ousia", .{
        .target = target,
        .optimize = optimize,
        .layers = @as([]const []const u8, &layers),
    });

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (layers) |layer| {
        module.addImport(layer, engine.module(layer));
    }
    const game = b.addExecutable(.{ .name = "window_example", .root_module = module });
    b.installArtifact(game);

    const content = ousia.contentTools(b, engine);
    content.installAsset(.texture, "assets/tiles.png");

    const run = b.addRunArtifact(game);
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run the example").dependOn(&run.step);
}
