//! A pass's pipelines for one kind of target, each perhaps once more with
//! code that traces rays for reflections, and which of the two a material needs.

const std = @import("std");
const Pipeline = @import("Pipeline.zig");
const Material = @import("../Material.zig");

/// `Variant` says what a pipeline is for. Those only some scenes need are
/// missing until compiled; its `usual` names the one, always there, that a
/// material is drawn with meanwhile.
pub fn TraceablePipelines(comptime Variant: type) type {
    return struct {
        const Pipelines = @This();

        /// Those compiled so far.
        pub const Set = std.EnumArray(Variant, ?Pipeline);
        /// Which set a pipeline is of.
        pub const Choice = enum { plain, traced };

        pub const Wanted = std.EnumSet(Variant);

        plain: Set,
        /// Null when the scene traces nothing.
        traced: ?Set = null,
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

        /// The plain one also while the traced one is not compiled yet, and
        /// `material`'s usual one while neither is.
        pub fn get(pipelines: *const Pipelines, variant: Variant, material: *const Material) Pipeline {
            if (pipelines.choose(material) == .traced) {
                pipelines.wanted.insert(variant);
                if (pipelines.traced.?.get(variant)) |traced| return traced;
            }
            return pipelines.plain.get(variant) orelse pipelines.plain.get(.usual(material)).?;
        }
    };
}

const testing = std.testing;
const TestVariant = enum {
    opaque_one,
    glass_one,

    fn usual(_: *const Material) TestVariant {
        return .opaque_one;
    }
};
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

test "a surface is drawn as usual while the pipeline of its own is not compiled" {
    var wanted: TestPipelines.Wanted = .empty;
    var pipelines: TestPipelines = .{ .plain = .initFill(testPipeline(1)), .wanted = &wanted };
    pipelines.plain.set(.glass_one, null);
    try testing.expectEqual(testPipeline(1), pipelines.get(.glass_one, &.{}));
    pipelines.plain.set(.glass_one, testPipeline(3));
    try testing.expectEqual(testPipeline(3), pipelines.get(.glass_one, &.{}));
}
