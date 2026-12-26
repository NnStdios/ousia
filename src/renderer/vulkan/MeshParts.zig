//! Draws the parts of a bound mesh, one indexed draw each with its own
//! material and the pipeline it needs. Shared by `MeshPass` and `SkinnedPass`.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Extra = @import("MaterialPipelines.zig").Extra;
const MaterialPipelines = @import("MaterialPipelines.zig").MaterialPipelines;
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const Shaders = @import("Shaders.zig");
const SubsurfacePass = @import("SubsurfacePass.zig");
const SurfaceDrawing = @import("SurfaceDrawing.zig");
const Textures = @import("Textures.zig");
const GlassTargets = @import("GlassTargets.zig");
const DrawList = @import("../DrawList.zig");
const Material = @import("../Material.zig");
const Overlay = @import("../Overlay.zig");

const log = core.log;

/// The pipelines of a mesh pass, alike in all but the fragment shader and
/// blending: detailed ones for `MaterialConstants.isDetailed` materials,
/// subsurface ones for opaque and masked ones scattering light inside, and
/// those splitting that light off for `SubsurfacePass` to spread,
/// blended ones for transparent materials, glass for those letting light
/// through (tinting what is behind when there is no copy of it), their
/// back faces drawn into `GlassTargets.back_format`, and
/// the depth of transparent layers peeled one at a time (see `GlassPass`).
pub const Variant = enum {
    plain,
    detailed,
    subsurface,
    subsurface_split,
    blended,
    detailed_blended,
    glass,
    glass_tinted,
    glass_back,
    peel,

    pub fn of(material: *const Material) Variant {
        return if (material.scattersInside() and !material.isTransparent()) .subsurface else .usual(material);
    }

    /// As `material` is drawn without its subsurface.
    pub fn usual(material: *const Material) Variant {
        if (material.letsLightThrough()) return .glass;
        const detailed = MaterialConstants.isDetailed(material);
        if (material.isTransparent()) return if (detailed) .detailed_blended else .blended;
        return if (detailed) .detailed else .plain;
    }

    fn fragmentEntry(variant: Variant) [:0]const u8 {
        return switch (variant) {
            .plain => "fragmentMain",
            .detailed => "fragmentDetailed",
            .subsurface => "fragmentSubsurface",
            .subsurface_split => "fragmentSubsurfaceSplit",
            .blended => "fragmentBlended",
            .detailed_blended => "fragmentDetailedBlended",
            .glass => "fragmentGlass",
            .glass_tinted => "fragmentGlassTinted",
            .glass_back => "fragmentGlassBack",
            .peel => "fragmentPeel",
        };
    }

    /// As `material` is drawn on `side`.
    pub fn onSide(material: *const Material, side: Side) Variant {
        return switch (side) {
            .front => .of(material),
            .front_split => .subsurface_split,
            .front_tinted => if (material.letsLightThrough()) .glass_tinted else .of(material),
            .glass_back => .glass_back,
            .peel => .peel,
        };
    }

    /// `desc` and `key` as this variant draws: transparent ones over the
    /// target writing no depth, back faces into their own target keeping
    /// the nearest, and peeled layers into a depth target keeping the farthest.
    pub fn filled(variant: Variant, desc: Pipeline.Desc, key: PipelineVariants.Key) struct { Pipeline.Desc, PipelineVariants.Key } {
        var result = desc;
        result.fragment_entry = key.sceneEntry(variant.fragmentEntry());
        switch (variant) {
            .plain, .detailed, .subsurface => return .{ result, key },
            .subsurface_split => return .{ result, key.splitting() },
            .blended, .detailed_blended, .glass => {
                result.depth_write = false;
                return .{ result, key.blended() };
            },
            .glass_tinted => {
                result.depth_write = false;
                return .{ result, key.tinted() };
            },
            .glass_back => {
                result.fragment_entry = variant.fragmentEntry();
                return .{ result, .{ .color_format = GlassTargets.back_format, .depth_format = key.depth_format } };
            },
            .peel => {
                result.fragment_entry = variant.fragmentEntry();
                result.depth_farthest = true;
                return .{ result, .{ .color_format = .undefined, .depth_format = key.depth_format } };
            },
        }
    }

    /// Those not for subsurfaces are always needed.
    fn need(variant: Variant, subsurface: PipelineVariants.SubsurfaceNeed) PipelineVariants.Need {
        return switch (variant) {
            .subsurface => subsurface.joined,
            .subsurface_split => subsurface.split,
            else => .now,
        };
    }
};

/// One pipeline per `Variant`.
pub const Pipelines = MaterialPipelines(Variant);

/// What a pass builds its `Pipelines` from, per kind of target.
pub const Variants = struct {
    variants: std.EnumArray(Variant, PipelineVariants) = .initFill(.{}),
    /// Those that something drawn needed extras in.
    wanted: Pipelines.Wanted = .initFill(.empty),

    pub fn free(all: *Variants, builder: PipelineVariants.Builder) void {
        for (&all.variants.values) |*variants| variants.free(builder);
    }

    /// `desc`'s fragment entry is filled in here. Those tracing too if `key`
    /// is `traced`, for materials under `roughness_max`, and those shading
    /// relief or seen through fog if it says so, each compiled in the background once a material
    /// needs it. Those for subsurfaces are there as soon as `subsurface` says.
    pub fn get(all: *Variants, builder: PipelineVariants.Builder, key: PipelineVariants.Key, desc: Pipeline.Desc, roughness_max: f32, subsurface: PipelineVariants.SubsurfaceNeed) PipelineVariants.Error!Pipelines {
        return .{
            .sets = try all.sets(builder, key, desc, subsurface),
            .wanted = &all.wanted,
            .traces = key.traced,
            .roughness_max = roughness_max,
            .shades_relief = key.relief_shadows,
            .in_fog = key.ground_fog,
        };
    }

    fn sets(all: *Variants, builder: PipelineVariants.Builder, key: PipelineVariants.Key, desc: Pipeline.Desc, subsurface: PipelineVariants.SubsurfaceNeed) PipelineVariants.Error!Pipelines.Sets {
        var result: Pipelines.Sets = .initFill(.initFill(null));
        for (std.enums.values(Extra)) |extra| {
            if (!extra.isIn(key)) continue;
            for (std.enums.values(Variant)) |variant| {
                const variant_desc, const variant_key = variant.filled(desc, extra.only(key));
                const need: PipelineVariants.Need = if (extra == .none) variant.need(subsurface) else if (all.wanted.get(extra).contains(variant)) .soon else .not;
                result.getPtr(extra).set(variant, try all.variants.getPtr(variant).getNeeded(builder, variant_key, variant_desc, need));
            }
        }
        return result;
    }

    /// Adds what `get` builds for `key`, which does not trace, to `warm_up`,
    /// but what is for subsurfaces, as few scenes have any.
    pub fn warmUp(all: *const Variants, builder: PipelineVariants.Builder, key: PipelineVariants.Key, desc: Pipeline.Desc, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
        for (std.enums.values(Variant)) |variant| {
            if (variant.need(.{}) == .not) continue;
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
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipelines.plain(.plain).?.layout, 0, &.{textures.set}, null);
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
    /// Those of the draw the parts belong to.
    overlays: Overlay.Set = .empty,
};

/// `constants` points at a pass's push constants, whose `material`,
/// `shader_data`, and `sections` are filled in per part. A null `parts` draws all
/// `index_count` indices plainly. Transparent parts are left for `drawPart`,
/// and so are those of draw `index` for `SubsurfacePass`; see `SurfaceDrawing.leavesApart`.
pub fn draw(state: *MeshParts, d: Drawing, index_count: u32, index: usize, parts: ?[]const DrawList.Part, constants: anytype) SurfaceDrawing.Error!void {
    const whole = [_]DrawList.Part{.{ .first_index = 0, .index_count = index_count }};
    for (parts orelse &whole, 0..) |part, i| {
        if (part.material.isTransparent()) continue;
        const piece: SubsurfacePass.Piece = .{ .pass = d.pass, .index = @intCast(index), .part = @intCast(i) };
        if (try d.surfaces.leavesApart(part.material, piece, d.pipelines)) continue;
        try state.drawPart(d, index_count, part, .front, constants);
    }
}

/// Which side of a part to draw: the front as its material says, or with
/// the light entering it split off (`PipelineVariants.Key.split`), or with
/// glass tinting what is behind as there is no copy of it, the back faces of
/// glass, or of what light may come through, into an image of `GlassTargets.back_format`,
/// or the front's depth into a peeled layer.
pub const Side = enum {
    front,
    front_split,
    front_tinted,
    glass_back,
    peel,

    /// The faces `material` is drawn with on this side. Glass that is not
    /// thin-walled shows only its front faces; its back faces are where light leaves.
    pub fn cullMode(side: Side, material: *const Material) vk.CullModeFlags {
        return switch (side) {
            .glass_back => .{ .front = true },
            .front, .front_split, .front_tinted, .peel => if (material.letsLightThrough() and !material.thin_walled) .{ .back = true } else MaterialConstants.cullMode(material),
        };
    }
};

/// Draws one part, transparent or not, as `draw` does. A part past the
/// mesh's end is skipped, and a destroyed texture reads as absent (each logged once).
pub fn drawPart(state: *MeshParts, d: Drawing, index_count: u32, part: DrawList.Part, side: Side, constants: anytype) SurfaceDrawing.Error!void {
    if (@as(u64, part.first_index) + part.index_count > index_count) {
        if (!state.warned_bad_part) log.warn(.render, "a mesh part reaches past its mesh's indices; skipping it (logged once)", .{});
        state.warned_bad_part = true;
        return;
    }
    var stale = false;
    constants.material = .init(part.material, d.textures, &stale);
    constants.shader_data = try d.surfaces.data(part.material, &stale);
    constants.sections = try d.surfaces.sections(part.material, &stale);
    if (stale and !state.warned_stale_texture) {
        log.warn(.render, "a mesh part used a destroyed texture; drawing without it (logged once)", .{});
        state.warned_stale_texture = true;
    }
    const pipeline = switch (side) {
        .front, .front_split, .front_tinted => try d.surfaces.pipeline(part.material, d.overlays, d.pass, side) orelse d.pipelines.get(.onSide(part.material, side), part.material),
        .glass_back, .peel => d.pipelines.get(.onSide(part.material, side), part.material),
    };
    if (state.bound != pipeline.handle) {
        d.vkd.cmdBindPipeline(d.command_buffer, .graphics, pipeline.handle);
        state.bound = pipeline.handle;
    }
    d.vkd.cmdSetCullMode(d.command_buffer, side.cullMode(part.material));
    d.vkd.cmdPushConstants(d.command_buffer, pipeline.layout, d.stages, 0, @sizeOf(@TypeOf(constants.*)), constants);
    d.vkd.cmdDrawIndexed(d.command_buffer, part.index_count, 1, part.first_index, 0, 0);
}

test "transparent materials draw blended, keeping their details" {
    try std.testing.expectEqual(.plain, Variant.of(&.{}));
    try std.testing.expectEqual(.blended, Variant.of(&.{ .blend = true }));
    try std.testing.expectEqual(.detailed_blended, Variant.of(&.{ .blend = true, .specular_color = .gray(0.5) }));
    try std.testing.expectEqual(.detailed, Variant.of(&.{ .specular_color = .gray(0.5) }));
    try std.testing.expectEqual(.glass, Variant.of(&.{ .blend = true, .transmission = .{} }));
    try std.testing.expectEqual(.glass_tinted, Variant.onSide(&.{ .transmission = .{} }, .front_tinted));
    try std.testing.expectEqual(.blended, Variant.onSide(&.{ .blend = true }, .front_tinted));
}

test "opaque and masked materials are drawn with their subsurface, transparent ones without" {
    try std.testing.expectEqual(.subsurface, Variant.of(&.{ .subsurface = .{} }));
    try std.testing.expectEqual(.subsurface, Variant.of(&.{ .subsurface = .{}, .alpha_cutoff = 0.5 }));
    try std.testing.expectEqual(.detailed, Variant.usual(&.{ .subsurface = .{}, .coat = .{} }));
    try std.testing.expectEqual(.plain, Variant.of(&.{ .subsurface = .{ .weight = .of(0) } }));
    try std.testing.expectEqual(.blended, Variant.of(&.{ .subsurface = .{}, .blend = true }));
    try std.testing.expectEqual(.glass, Variant.of(&.{ .subsurface = .{}, .transmission = .{} }));
}

test "solid glass shows only its front faces, thin glass both sides" {
    const solid_glass: Material = .{ .transmission = .{}, .double_sided = true };
    const thin_glass: Material = .{ .transmission = .{}, .double_sided = true, .thin_walled = true };
    try std.testing.expectEqual(vk.CullModeFlags{ .back = true }, Side.front.cullMode(&solid_glass));
    try std.testing.expectEqual(vk.CullModeFlags{}, Side.peel.cullMode(&thin_glass));
    try std.testing.expectEqual(vk.CullModeFlags{ .front = true }, Side.glass_back.cullMode(&thin_glass));
}
