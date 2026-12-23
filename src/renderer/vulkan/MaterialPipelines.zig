//! A pass's pipelines for one kind of target, each perhaps again with code
//! only some materials need, and which of them a material is drawn with.

const std = @import("std");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const Material = @import("../Material.zig");

/// The code a pipeline has beside the usual.
pub const Extra = enum {
    none,
    /// Traces rays for reflections.
    traced,
    /// Lets the material's relief shade it.
    relief,
    traced_relief,

    pub fn of(with_traces: bool, with_relief: bool) Extra {
        if (with_traces) return if (with_relief) .traced_relief else .traced;
        return if (with_relief) .relief else .none;
    }

    /// Whether a scene drawn with `key` may need it.
    pub fn isIn(extra: Extra, key: PipelineVariants.Key) bool {
        return (key.traced or !extra.traces()) and (key.relief_shadows or !extra.shadesRelief());
    }

    /// The scene's `key` with this and nothing else it may need.
    pub fn only(extra: Extra, key: PipelineVariants.Key) PipelineVariants.Key {
        return key.tracing(extra.traces()).shadingRelief(extra.shadesRelief());
    }

    fn traces(extra: Extra) bool {
        return extra == .traced or extra == .traced_relief;
    }

    fn shadesRelief(extra: Extra) bool {
        return extra == .relief or extra == .traced_relief;
    }
};

/// `Variant` says what a pipeline is for. Those only some scenes need are
/// missing until compiled; its `usual` names the one, always there, that a
/// material is drawn with meanwhile.
pub fn MaterialPipelines(comptime Variant: type) type {
    return struct {
        const Pipelines = @This();

        /// Those compiled so far.
        pub const Set = std.EnumArray(Variant, ?Pipeline);
        pub const Sets = std.EnumArray(Extra, Set);
        /// Per extra, the variants a material needed it in, so that only
        /// those are compiled.
        pub const Wanted = std.EnumArray(Extra, std.EnumSet(Variant));

        /// Those with `Extra.none` do not wait for a material to want them.
        sets: Sets,
        wanted: *Wanted,
        /// Whether the scene has something to trace.
        traces: bool = false,
        /// See `TracedReflections.roughness_max`.
        roughness_max: f32 = 0,
        /// See `Renderer.setReliefShadows`.
        shades_relief: bool = false,

        /// Extras cost a surface even where they show nothing, so only one
        /// that can show them has them.
        pub fn extraOf(pipelines: *const Pipelines, material: *const Material) Extra {
            return .of(pipelines.traces and material.canMirror(pipelines.roughness_max), pipelines.shades_relief and material.hasRelief());
        }

        /// The one without its extra also while that is not compiled yet, and
        /// `material`'s usual one while neither is.
        pub fn get(pipelines: *const Pipelines, variant: Variant, material: *const Material) Pipeline {
            const extra = pipelines.extraOf(material);
            pipelines.wanted.getPtr(extra).insert(variant);
            if (pipelines.sets.get(extra).get(variant)) |own| return own;
            return pipelines.plain(variant) orelse pipelines.plain(.usual(material)).?;
        }

        /// The one without extras; null until it is compiled.
        pub fn plain(pipelines: *const Pipelines, variant: Variant) ?Pipeline {
            return pipelines.sets.getPtrConst(.none).get(variant);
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
const TestPipelines = MaterialPipelines(TestVariant);
const smooth: Material = .{ .specular_roughness = .of(0.1) };
const rough: Material = .{ .specular_roughness = .of(0.5) };

fn testPipeline(id: u64) Pipeline {
    return .{ .handle = @fromBackingInt(id), .layout = .null };
}

/// Pipeline 1 without extras, none with any.
fn testSets() TestPipelines.Sets {
    var sets: TestPipelines.Sets = .initFill(.initFill(null));
    sets.set(.none, .initFill(testPipeline(1)));
    return sets;
}

test "only smooth surfaces trace, and only while a scene traces anything" {
    var wanted: TestPipelines.Wanted = .initFill(.empty);
    var pipelines: TestPipelines = .{ .sets = testSets(), .wanted = &wanted, .roughness_max = 0.3 };
    try testing.expectEqual(.none, pipelines.extraOf(&smooth));
    pipelines.traces = true;
    try testing.expectEqual(.traced, pipelines.extraOf(&smooth));
    try testing.expectEqual(.none, pipelines.extraOf(&rough));
}

test "only surfaces with relief are shaded by it, and only while it is on" {
    const image: Material.Image = .{ .texture = undefined };
    var wall = rough;
    wall.horizons_even.image = image;
    wall.horizons_odd.image = image;
    var tiles = wall;
    tiles.specular_roughness = .of(0.1);
    var wanted: TestPipelines.Wanted = .initFill(.empty);
    var pipelines: TestPipelines = .{ .sets = testSets(), .wanted = &wanted, .roughness_max = 0.3, .traces = true };
    try testing.expectEqual(.none, pipelines.extraOf(&wall));
    pipelines.shades_relief = true;
    try testing.expectEqual(.relief, pipelines.extraOf(&wall));
    try testing.expectEqual(.none, pipelines.extraOf(&rough));
    try testing.expectEqual(.traced_relief, pipelines.extraOf(&tiles));
}

test "an extra's key asks for nothing the scene does not" {
    const scene: PipelineVariants.Key = .{ .color_format = .r8g8b8a8_unorm, .sun_shadows = true, .traced = true, .relief_shadows = true };
    const plain = Extra.none.only(scene);
    try testing.expect(!plain.traced and !plain.relief_shadows and plain.sun_shadows);
    try testing.expect(Extra.relief.only(scene).relief_shadows and !Extra.relief.only(scene).traced);
    try testing.expect(Extra.none.isIn(plain) and !Extra.relief.isIn(plain) and !Extra.traced_relief.isIn(Extra.traced.only(scene)));
    try testing.expectEqual(scene, Extra.traced_relief.only(scene));
}

test "a surface asks for the pipeline with its extra and is drawn plainly until it is compiled" {
    var wanted: TestPipelines.Wanted = .initFill(.empty);
    var pipelines: TestPipelines = .{ .sets = testSets(), .wanted = &wanted, .roughness_max = 0.3, .traces = true };
    try testing.expectEqual(testPipeline(1), pipelines.get(.glass_one, &rough));
    try testing.expectEqual(0, wanted.get(.traced).count());
    try testing.expectEqual(testPipeline(1), pipelines.get(.glass_one, &smooth));
    try testing.expect(wanted.get(.traced).contains(.glass_one) and !wanted.get(.traced).contains(.opaque_one));
    pipelines.sets.getPtr(.traced).set(.glass_one, testPipeline(2));
    try testing.expectEqual(testPipeline(2), pipelines.get(.glass_one, &smooth));
}

test "a surface is drawn as usual while the pipeline of its own is not compiled" {
    var wanted: TestPipelines.Wanted = .initFill(.empty);
    var pipelines: TestPipelines = .{ .sets = testSets(), .wanted = &wanted };
    pipelines.sets.getPtr(.none).set(.glass_one, null);
    try testing.expectEqual(testPipeline(1), pipelines.get(.glass_one, &.{}));
    pipelines.sets.getPtr(.none).set(.glass_one, testPipeline(3));
    try testing.expectEqual(testPipeline(3), pipelines.get(.glass_one, &.{}));
}
