//! A pass's pipelines for one kind of target, each perhaps once more with
//! code that traces rays for reflections, and which of the two a material needs.

const std = @import("std");
const Pipeline = @import("Pipeline.zig");
const Material = @import("../Material.zig");

/// `Variant` says what a pipeline is for.
pub fn TraceablePipelines(comptime Variant: type) type {
    return struct {
        const Pipelines = @This();

        pub const Set = std.EnumArray(Variant, Pipeline);
        /// Which set a pipeline is of.
        pub const Choice = enum { plain, traced };

        plain: Set,
        /// Null when the scene traces nothing.
        traced: ?Set = null,
        /// See `TracedReflections.roughness_max`.
        roughness_max: f32 = 0,

        /// Tracing costs a surface even where its rays meet nothing, so only
        /// one that can show what they meet does.
        pub fn choose(pipelines: *const Pipelines, material: *const Material) Choice {
            return if (pipelines.traced != null and material.canMirror(pipelines.roughness_max)) .traced else .plain;
        }

        pub fn get(pipelines: *const Pipelines, variant: Variant, material: *const Material) Pipeline {
            return switch (pipelines.choose(material)) {
                .plain => pipelines.plain.get(variant),
                .traced => pipelines.traced.?.get(variant),
            };
        }
    };
}

test "only smooth surfaces trace, and only while a scene traces anything" {
    var pipelines: TraceablePipelines(enum { one }) = .{ .plain = .initFill(undefined), .roughness_max = 0.3 };
    const smooth: Material = .{ .specular_roughness = .of(0.1) };
    const rough: Material = .{ .specular_roughness = .of(0.5) };
    try std.testing.expectEqual(.plain, pipelines.choose(&smooth));
    pipelines.traced = .initFill(undefined);
    try std.testing.expectEqual(.traced, pipelines.choose(&smooth));
    try std.testing.expectEqual(.plain, pipelines.choose(&rough));
}
