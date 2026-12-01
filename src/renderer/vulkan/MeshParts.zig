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

const log = core.log;

/// A pipeline for plain materials and one for detailed ones, alike in all
/// but the fragment shader; see `MaterialConstants.isDetailed`.
pub const Pair = struct {
    plain: Pipeline,
    detailed: Pipeline,
};

/// What a pass builds its `Pair` from, per kind of target.
pub const Variants = struct {
    plain: PipelineVariants = .{},
    detailed: PipelineVariants = .{},

    pub fn free(variants: *Variants, builder: PipelineVariants.Builder) void {
        variants.plain.free(builder);
        variants.detailed.free(builder);
    }

    /// `desc`'s fragment entry is filled in here.
    pub fn get(variants: *Variants, builder: PipelineVariants.Builder, key: PipelineVariants.Key, desc: Pipeline.Desc) PipelineVariants.Error!Pair {
        return .{
            .plain = try variants.plain.get(builder, key, withEntry(desc, key, "fragmentMain")),
            .detailed = try variants.detailed.get(builder, key, withEntry(desc, key, "fragmentDetailed")),
        };
    }

    /// Adds what `get` would build to `warm_up`.
    pub fn warmUp(variants: *const Variants, builder: PipelineVariants.Builder, key: PipelineVariants.Key, desc: Pipeline.Desc, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
        try variants.plain.warmUp(builder, key, withEntry(desc, key, "fragmentMain"), warm_up);
        try variants.detailed.warmUp(builder, key, withEntry(desc, key, "fragmentDetailed"), warm_up);
    }

    fn withEntry(desc: Pipeline.Desc, key: PipelineVariants.Key, entry: [:0]const u8) Pipeline.Desc {
        var result = desc;
        result.fragment_entry = key.sceneEntry(entry);
        return result;
    }
};

/// Remembers what was logged, so a bad list does not flood the log.
pub const MeshParts = @This();

/// Of the recording under way.
bound: ?vk.Pipeline = null,
warned_stale_texture: bool = false,
warned_bad_part: bool = false,

/// Begins a recording: binds the set, which every pipeline of `pair` shares.
pub fn begin(state: *MeshParts, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, pair: Pair, textures: *const Textures) void {
    state.bound = null;
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pair.plain.layout, 0, &.{textures.set}, null);
}

/// `constants` points at a pass's push constants, whose `material` and
/// `shader_data` are filled in per part. A null `parts` draws all `index_count` indices
/// plainly. A part past the mesh's end is skipped, and a destroyed texture
/// reads as absent (each logged once).
pub fn draw(
    state: *MeshParts,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    pair: Pair,
    surfaces: SurfaceDrawing,
    pass: Shaders.ScenePass,
    stages: vk.ShaderStageFlags,
    textures: *const Textures,
    index_count: u32,
    parts: ?[]const DrawList.Part,
    constants: anytype,
) SurfaceDrawing.Error!void {
    const whole = [_]DrawList.Part{.{ .first_index = 0, .index_count = index_count }};
    for (parts orelse &whole) |part| {
        if (@as(u64, part.first_index) + part.index_count > index_count) {
            if (!state.warned_bad_part) log.warn(.render, "a mesh part reaches past its mesh's indices; skipping it (logged once)", .{});
            state.warned_bad_part = true;
            continue;
        }
        var stale = false;
        constants.material = .init(part.material, textures, &stale);
        constants.shader_data = try surfaces.data(part.material, &stale);
        if (stale and !state.warned_stale_texture) {
            log.warn(.render, "a mesh part used a destroyed texture; drawing without it (logged once)", .{});
            state.warned_stale_texture = true;
        }
        const plain = if (MaterialConstants.isDetailed(part.material)) pair.detailed else pair.plain;
        const pipeline = try surfaces.pipeline(part.material, pass) orelse plain;
        if (state.bound != pipeline.handle) {
            vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
            state.bound = pipeline.handle;
        }
        vkd.cmdSetCullMode(command_buffer, MaterialConstants.cullMode(part.material));
        vkd.cmdPushConstants(command_buffer, pipeline.layout, stages, 0, @sizeOf(@TypeOf(constants.*)), constants);
        vkd.cmdDrawIndexed(command_buffer, part.index_count, 1, part.first_index, 0, 0);
    }
}
