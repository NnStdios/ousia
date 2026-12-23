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

        /// Those compiled so far.
        pub const TracedSet = std.EnumArray(Variant, ?Pipeline);
        pub const Wanted = std.EnumSet(Variant);

        plain: Set,
        /// Null when the scene traces nothing.
        traced: ?TracedSet = null,
        /// Gets the variants whose traced pipeline a material needs, so that
        /// only those are compiled.
        wanted: *Wanted,
        /// See `TracedReflections.roughness_max`.
        roughness_max: f32 = 0,

        /// Tracing costs a surface even where its rays meet nothing, so only
        /// one that can show what they meet does.
        pub fn choose(pipelines: *const Pipelines, material: *const Material) Choice {
            return if (pipelines.traced != null and material.canMirror(pipelines.roughness_max)) .traced else .plain;
        }

        /// The plain one also while the traced one is not compiled yet.
        pub fn get(pipelines: *const Pipelines, variant: Variant, material: *const Material) Pipeline {
            const plain = pipelines.plain.get(variant);
            if (pipelines.choose(material) == .plain) return plain;
            pipelines.wanted.insert(variant);
            return pipelines.traced.?.get(variant) orelse plain;
        }
    };
}

const testing = std.testing;
const TestVariant = enum { opaque_one, glass_one };
const TestPipelines = TraceablePipelines(TestVariant);

fn testPipeline(id: u64) Pipeline {
    return .{ .handle = @fromBackingInt(id), .layout = .null };
}

test "only smooth surfaces trace, and only while a scene traces anything" {
    var wanted: TestPipelines.Wanted = .empty;
    var pipelines: TestPipelines = .{ .plain = .initFill(testPipeline(1)), .wanted = &wanted, .roughness_max = 0.3 };
    const smooth: Material = .{ .specular_roughness = .of(0.1) };
    const rough: Material = .{ .specular_roughness = .of(0.5) };
    try testing.expectEqual(.plain, pipelines.choose(&smooth));
    pipelines.traced = .initFill(testPipeline(2));
    try testing.expectEqual(.traced, pipelines.choose(&smooth));
    try testing.expectEqual(.plain, pipelines.choose(&rough));
}

test "a surface asks for its traced pipeline and is drawn plainly until it is compiled" {
    var wanted: TestPipelines.Wanted = .empty;
    var pipelines: TestPipelines = .{ .plain = .initFill(testPipeline(1)), .traced = .initFill(null), .wanted = &wanted, .roughness_max = 0.3 };
    const smooth: Material = .{ .specular_roughness = .of(0.1) };
    try testing.expectEqual(testPipeline(1), pipelines.get(.glass_one, &.{ .specular_roughness = .of(0.5) }));
    try testing.expectEqual(0, wanted.count());
    try testing.expectEqual(testPipeline(1), pipelines.get(.glass_one, &smooth));
    try testing.expect(wanted.contains(.glass_one) and !wanted.contains(.opaque_one));
    pipelines.traced.?.set(.glass_one, testPipeline(2));
    try testing.expectEqual(testPipeline(2), pipelines.get(.glass_one, &smooth));
}
