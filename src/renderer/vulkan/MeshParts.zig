//! Draws the parts of a bound mesh, one indexed draw each with its own
//! material and the pipeline it needs. Shared by `MeshPass` and `SkinnedPass`.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const Shaders = @import("Shaders.zig");
const SurfaceDrawing = @import("SurfaceDrawing.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Material = @import("../Material.zig");

const log = core.log;

/// The pipelines of a mesh pass, alike in all but the fragment shader and
/// blending: detailed ones for `MaterialConstants.isDetailed` materials,
/// blended ones for transparent materials.
pub const Variant = enum {
    plain,
    detailed,
    blended,
    detailed_blended,

    pub fn of(material: *const Material) Variant {
        const detailed = MaterialConstants.isDetailed(material);
        if (material.isTransparent()) return if (detailed) .detailed_blended else .blended;
        return if (detailed) .detailed else .plain;
    }

    pub fn isBlended(variant: Variant) bool {
        return variant == .blended or variant == .detailed_blended;
    }

    fn fragmentEntry(variant: Variant) [:0]const u8 {
        return switch (variant) {
            .plain => "fragmentMain",
            .detailed => "fragmentDetailed",
            .blended => "fragmentBlended",
            .detailed_blended => "fragmentDetailedBlended",
        };
    }

    /// `desc` and `key` as this variant draws: blended ones over the target, writing no depth.
    fn filled(variant: Variant, desc: Pipeline.Desc, key: PipelineVariants.Key) struct { Pipeline.Desc, PipelineVariants.Key } {
        var result = desc;
        result.fragment_entry = key.sceneEntry(variant.fragmentEntry());
        if (!variant.isBlended()) return .{ result, key };
        result.depth_write = false;
        return .{ result, key.blended() };
    }
};

/// One pipeline per `Variant`.
pub const Pipelines = std.EnumArray(Variant, Pipeline);

/// What a pass builds its `Pipelines` from, per kind of target.
pub const Variants = struct {
    variants: std.EnumArray(Variant, PipelineVariants) = .initFill(.{}),

    pub fn free(all: *Variants, builder: PipelineVariants.Builder) void {
        for (&all.variants.values) |*variants| variants.free(builder);
    }

    /// `desc`'s fragment entry is filled in here.
    pub fn get(all: *Variants, builder: PipelineVariants.Builder, key: PipelineVariants.Key, desc: Pipeline.Desc) PipelineVariants.Error!Pipelines {
        var pipelines: Pipelines = undefined;
        for (std.enums.values(Variant)) |variant| {
            const variant_desc, const variant_key = variant.filled(desc, key);
            pipelines.set(variant, try all.variants.getPtr(variant).get(builder, variant_key, variant_desc));
        }
        return pipelines;
    }

    /// Adds what `get` would build to `warm_up`.
    pub fn warmUp(all: *const Variants, builder: PipelineVariants.Builder, key: PipelineVariants.Key, desc: Pipeline.Desc, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
        for (std.enums.values(Variant)) |variant| {
            const variant_desc, const variant_key = variant.filled(desc, key);
            try all.variants.getPtrConst(variant).warmUp(builder, variant_key, variant_desc, warm_up);
        }
    }
};

/// Remembers what was logged, so a bad list does not flood the log.
pub const MeshParts = @This();

/// Of the recording under way.
bound: ?vk.Pipeline = null,
warned_stale_texture: bool = false,
warned_bad_part: bool = false,

/// Begins a recording: binds the set, which every pipeline of `pipelines` shares.
pub fn begin(state: *MeshParts, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, pipelines: Pipelines, textures: *const Textures) void {
    state.bound = null;
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipelines.get(.plain).layout, 0, &.{textures.set}, null);
}

/// What drawing parts draws with.
pub const Drawing = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    pipelines: Pipelines,
    surfaces: SurfaceDrawing,
    pass: Shaders.ScenePass,
    stages: vk.ShaderStageFlags,
    textures: *const Textures,
};

/// `constants` points at a pass's push constants, whose `material` and
/// `shader_data` are filled in per part. A null `parts` draws all
/// `index_count` indices plainly. Transparent parts are left for `drawPart`.
pub fn draw(state: *MeshParts, d: Drawing, index_count: u32, parts: ?[]const DrawList.Part, constants: anytype) SurfaceDrawing.Error!void {
    const whole = [_]DrawList.Part{.{ .first_index = 0, .index_count = index_count }};
    for (parts orelse &whole) |part| {
        if (part.material.isTransparent()) continue;
        try state.drawPart(d, index_count, part, constants);
    }
}

/// Draws one part, transparent or not, as `draw` does. A part past the
/// mesh's end is skipped, and a destroyed texture reads as absent (each logged once).
pub fn drawPart(state: *MeshParts, d: Drawing, index_count: u32, part: DrawList.Part, constants: anytype) SurfaceDrawing.Error!void {
    if (@as(u64, part.first_index) + part.index_count > index_count) {
        if (!state.warned_bad_part) log.warn(.render, "a mesh part reaches past its mesh's indices; skipping it (logged once)", .{});
        state.warned_bad_part = true;
        return;
    }
    var stale = false;
    constants.material = .init(part.material, d.textures, &stale);
    constants.shader_data = try d.surfaces.data(part.material, &stale);
    if (stale and !state.warned_stale_texture) {
        log.warn(.render, "a mesh part used a destroyed texture; drawing without it (logged once)", .{});
        state.warned_stale_texture = true;
    }
    const own = try d.surfaces.pipeline(part.material, d.pass);
    const pipeline = own orelse d.pipelines.get(.of(part.material));
    if (state.bound != pipeline.handle) {
        d.vkd.cmdBindPipeline(d.command_buffer, .graphics, pipeline.handle);
        state.bound = pipeline.handle;
    }
    d.vkd.cmdSetCullMode(d.command_buffer, MaterialConstants.cullMode(part.material));
    d.vkd.cmdPushConstants(d.command_buffer, pipeline.layout, d.stages, 0, @sizeOf(@TypeOf(constants.*)), constants);
    d.vkd.cmdDrawIndexed(d.command_buffer, part.index_count, 1, part.first_index, 0, 0);
}

test "transparent materials draw blended, keeping their details" {
    try std.testing.expectEqual(.plain, Variant.of(&.{}));
    try std.testing.expectEqual(.blended, Variant.of(&.{ .blend = true }));
    try std.testing.expectEqual(.detailed_blended, Variant.of(&.{ .blend = true, .specular_color = .gray(0.5) }));
    try std.testing.expectEqual(.detailed, Variant.of(&.{ .specular_color = .gray(0.5) }));
}
