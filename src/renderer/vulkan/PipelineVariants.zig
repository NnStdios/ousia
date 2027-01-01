//! One pipeline per kind of target it draws into, each built the first time
//! it is wanted.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Device = @import("Device.zig");
const Frame = @import("../Frame.zig");
const Overlay = @import("../Overlay.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineQueue = @import("PipelineQueue.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const SubsurfaceTargets = @import("SubsurfaceTargets.zig");
const Targets = @import("Targets.zig");

/// Owns its pipelines; free with `free` once the GPU is done with them. Main thread only.
pub const PipelineVariants = @This();

/// What a pipeline is built for.
pub const Key = struct {
    color_format: vk.Format,
    /// `.undefined` when rendering has no depth.
    depth_format: vk.Format = .undefined,
    blend: Pipeline.Blend = .none,
    /// See `Pipeline.Desc.sun_shadows`.
    sun_shadows: bool = false,
    /// Whether shiny surfaces trace rays for what moves; needs `Pipeline.Desc.traced_spirv`.
    traced: bool = false,
    /// See `Pipeline.Desc.relief_shadows`.
    relief_shadows: bool = false,
    /// See `Pipeline.Desc.ground_fog`.
    ground_fog: bool = false,
    /// Whether the light entering surfaces goes into images of its own
    /// (`SubsurfaceTargets.drawn_formats`) beside the colour.
    split: bool = false,
    /// The game's overlays on the surface; only for its own shaders and `Shaders.overlaid`.
    overlays: Overlay.Set = .empty,

    /// Whether what is drawn is only marked.
    pub fn isMask(key: Key) bool {
        return key.color_format == Targets.vulkanFormat(.mask, .undefined);
    }

    /// As transparent surfaces are drawn into it: premultiplied over what is there.
    pub fn blended(key: Key) Key {
        var result = key;
        result.blend = .premultiplied;
        return result;
    }

    /// As glass with no copy of what is behind is drawn into it: tinting
    /// that by blending (`Pipeline.Blend.tinted`). Masks are only marked, as by `blended`.
    pub fn tinted(key: Key) Key {
        var result = key;
        result.blend = if (key.isMask()) .premultiplied else .tinted;
        return result;
    }

    /// As lit surfaces of a scene are drawn into it, reading suns' shadow maps
    /// if the scene has any. Masks are not lit.
    pub fn litBySuns(key: Key, has_shadow_maps: bool) Key {
        var result = key;
        result.sun_shadows = has_shadow_maps and !key.isMask();
        return result;
    }

    /// As surfaces of a scene are drawn into it, those that can mirror
    /// tracing rays if `traces`. Masks mirror nothing.
    pub fn tracing(key: Key, traces: bool) Key {
        var result = key;
        result.traced = traces and !key.isMask();
        return result;
    }

    /// As surfaces of a scene are drawn into it, those with relief shaded by
    /// it if `shades`. Masks are not lit.
    pub fn shadingRelief(key: Key, shades: bool) Key {
        var result = key;
        result.relief_shadows = shades and !key.isMask();
        return result;
    }

    /// As surfaces of a scene are drawn into it, what blends seen through its
    /// ground fog if it `has_fog`. Masks show none.
    pub fn inGroundFog(key: Key, has_fog: bool) Key {
        var result = key;
        result.ground_fog = has_fog and !key.isMask();
        return result;
    }

    /// As surfaces that `overlays` reach are drawn into it. Masks are not lit.
    pub fn under(key: Key, overlays: Overlay.Set) Key {
        var result = key;
        result.overlays = if (key.isMask()) .empty else overlays;
        return result;
    }

    /// As surfaces whose light is spread over the screen are drawn into it.
    /// Masks spread nothing.
    pub fn splitting(key: Key) Key {
        var result = key;
        result.split = !key.isMask();
        return result;
    }

    /// The entry point scenes are drawn into it with, `usual` unless it is a mask.
    pub fn sceneEntry(key: Key, usual: [:0]const u8) [:0]const u8 {
        return if (key.isMask()) "fragmentMask" else usual;
    }
};

/// What building a pipeline needs, the same for all of them.
pub const Builder = struct {
    gpa: std.mem.Allocator,
    device: *const Device,
    cache: vk.PipelineCache,
    /// Where pipelines built ahead are taken from.
    warm_up: *PipelineWarmUp,
    set_layout: vk.DescriptorSetLayout,
};

/// When a pipeline that only some scenes draw with is needed.
pub const Need = enum {
    not,
    /// Compiled in the background, something else being drawn meanwhile.
    soon,
    /// For what is drawn only once.
    now,
};

/// When the pipelines drawing surfaces that scatter light inside are needed.
pub const SubsurfaceNeed = struct {
    /// Those drawing their light where it enters.
    joined: Need = .not,
    /// Those drawing it apart (`Key.split`), for `SubsurfacePass` to spread.
    split: Need = .not,
};

/// Building failures; the reason is logged before returning.
pub const Error = Pipeline.Error || std.mem.Allocator.Error;

const Variant = struct {
    key: Key,
    pipeline: Pipeline,
};

variants: std.ArrayList(Variant) = .empty,

/// Frees the pipelines; the GPU must be done with them. Not `deinit`, which
/// `zpool` would call without the builder.
pub fn free(all: *PipelineVariants, builder: Builder) void {
    for (all.variants.items) |*variant| variant.pipeline.deinit(builder.device);
    all.variants.deinit(builder.gpa);
    all.* = .{};
}

/// The pipeline for `key`, or null if it was not built yet.
pub fn find(all: *const PipelineVariants, key: Key) ?Pipeline {
    for (all.variants.items) |variant| if (std.meta.eql(variant.key, key)) return variant.pipeline;
    return null;
}

/// Of the pipelines like the one for `key` but with fewer of its overlays, the one with the most.
pub fn findFewerOverlays(all: *const PipelineVariants, key: Key) ?Pipeline {
    var best: ?*const Variant = null;
    for (all.variants.items) |*variant| {
        if (!std.meta.eql(variant.key.under(key.overlays), key) or !variant.key.overlays.subsetOf(key.overlays)) continue;
        if (best == null or variant.key.overlays.count() > best.?.key.overlays.count()) best = variant;
    }
    return if (best) |variant| variant.pipeline else null;
}

/// A pipeline that draws into the same targets as the one for `key`, but is lit by suns or relief otherwise: to stand in until
/// that one is compiled, as what is drawn with no other would be gone until then.
pub fn findOtherwiseLit(all: *const PipelineVariants, key: Key) ?Pipeline {
    for (all.variants.items) |*variant| {
        var like = variant.key;
        like.sun_shadows = key.sun_shadows;
        like.relief_shadows = key.relief_shadows;
        if (std.meta.eql(like, key)) return variant.pipeline;
    }
    return null;
}

/// The pipeline for `key`, built from `desc` (whose formats, blend,
/// `sun_shadows`, `relief_shadows`, `ground_fog`, `overlays`, and tracing are filled in here) if it was not yet.
pub fn get(all: *PipelineVariants, builder: Builder, key: Key, desc: Pipeline.Desc) Error!Pipeline {
    if (all.find(key)) |pipeline| return pipeline;
    try all.variants.ensureUnusedCapacity(builder.gpa, 1);
    const wanted = filled(builder, key, desc);
    const pipeline = if (builder.warm_up.takeNow(.{ .graphics = wanted })) |built| built.graphics else try Pipeline.init(builder.gpa, builder.device, builder.cache, wanted);
    all.variants.appendAssumeCapacity(.{ .key = key, .pipeline = pipeline });
    return pipeline;
}

/// As `get`, but null until it is compiled in the background, which the first call starts.
pub fn getCompiled(all: *PipelineVariants, builder: Builder, key: Key, desc: Pipeline.Desc) std.mem.Allocator.Error!?Pipeline {
    if (all.find(key)) |pipeline| return pipeline;
    try all.variants.ensureUnusedCapacity(builder.gpa, 1);
    const wanted: PipelineQueue.Desc = .{ .graphics = filled(builder, key, desc) };
    const built = try builder.warm_up.takeOrStart(wanted) orelse return null;
    all.variants.appendAssumeCapacity(.{ .key = key, .pipeline = built.graphics });
    return built.graphics;
}

/// The pipeline for `key` as soon as `need` says, null until then.
pub fn getNeeded(all: *PipelineVariants, builder: Builder, key: Key, desc: Pipeline.Desc, need: Need) Error!?Pipeline {
    return switch (need) {
        .not => null,
        .soon => all.getCompiled(builder, key, desc),
        .now => try all.get(builder, key, desc),
    };
}

/// Adds what `get` would build to `warm_up`.
pub fn warmUp(all: *const PipelineVariants, builder: Builder, key: Key, desc: Pipeline.Desc, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    if (all.find(key) == null) try warm_up.add(.{ .graphics = filled(builder, key, desc) });
}

fn filled(builder: Builder, key: Key, desc: Pipeline.Desc) Pipeline.Desc {
    var result = desc;
    result.color_format = key.color_format;
    result.depth_format = key.depth_format;
    result.blend = key.blend;
    if (key.split) result.extra_color_formats = &SubsurfaceTargets.drawn_formats;
    result.sun_shadows = key.sun_shadows;
    result.relief_shadows = key.relief_shadows;
    result.ground_fog = key.ground_fog;
    result.overlays = key.overlays;
    if (key.traced) result.fragment_spirv = desc.traced_spirv.?;
    result.set_layout = builder.set_layout;
    return result;
}

test "masks neither trace nor read shadows nor show fog or overlays, and what is blended keeps both" {
    const color: Key = .{ .color_format = .r8g8b8a8_unorm };
    const mask: Key = .{ .color_format = Targets.vulkanFormat(.mask, .undefined) };
    try std.testing.expect(color.splitting().split and !mask.splitting().split);
    try std.testing.expect(!mask.tracing(true).traced and !mask.litBySuns(true).sun_shadows and !mask.shadingRelief(true).relief_shadows and !mask.inGroundFog(true).ground_fog and mask.under(.full).overlays.count() == 0);
    try std.testing.expect(color.tracing(true).blended().traced);
    try std.testing.expect(color.litBySuns(true).tracing(true).sun_shadows);
    try std.testing.expect(!color.tracing(true).tracing(false).traced);
}

test "until a pipeline is compiled, the one with the most of its overlays stands in" {
    const gpa = std.testing.allocator;
    var all: PipelineVariants = .{};
    defer all.variants.deinit(gpa);
    const base: Key = .{ .color_format = .r8g8b8a8_unorm };
    const wet: Overlay.Set = .{ .mask = 0b001 };
    const wet_and_moss: Overlay.Set = .{ .mask = 0b011 };
    for ([_]Key{ base, base.under(wet), base.under(wet_and_moss), base.tracing(true).under(.{ .mask = 0b111 }) }, 1..) |key, i| {
        try all.variants.append(gpa, .{ .key = key, .pipeline = .{ .handle = @fromBackingInt(@intCast(i)), .layout = .null } });
    }
    try std.testing.expectEqual(@as(vk.Pipeline, @fromBackingInt(@intCast(3))), all.findFewerOverlays(base.under(.{ .mask = 0b1011 })).?.handle);
    try std.testing.expectEqual(@as(vk.Pipeline, @fromBackingInt(@intCast(2))), all.findFewerOverlays(base.under(.{ .mask = 0b101 })).?.handle);
    try std.testing.expectEqual(@as(vk.Pipeline, @fromBackingInt(@intCast(1))), all.findFewerOverlays(base.under(.{ .mask = 0b100 })).?.handle);
    try std.testing.expect(all.findFewerOverlays(base.shadingRelief(true).under(wet)) == null);
}

test "what is lit otherwise by suns or relief stands in, and nothing that draws into other targets" {
    const gpa = std.testing.allocator;
    var all: PipelineVariants = .{};
    defer all.variants.deinit(gpa);
    const base: Key = .{ .color_format = .r8g8b8a8_unorm };
    try all.variants.append(gpa, .{ .key = base.shadingRelief(true), .pipeline = .{ .handle = @fromBackingInt(@intCast(1)), .layout = .null } });
    try std.testing.expect(all.findOtherwiseLit(base.litBySuns(true)) != null and all.findOtherwiseLit(base) != null);
    try std.testing.expect(all.findOtherwiseLit(base.blended()) == null and all.findOtherwiseLit(base.tracing(true)) == null);
    try std.testing.expect(all.findOtherwiseLit(.{ .color_format = .r16g16b16a16_sfloat }) == null);
}
