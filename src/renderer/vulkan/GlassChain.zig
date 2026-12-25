//! Builds the copy of the scene that glass reads, with its smaller, blurrier
//! levels, by `shaders/glass_chain.slang`: two dispatches in place of a copy,
//! then a blit and a barrier per level. Each copy's levels are written as
//! storage images through a descriptor set of its own, from `allocSet`.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const barrier = @import("barrier.zig");
const ComputePipeline = @import("ComputePipeline.zig");
const Device = @import("Device.zig");
const Textures = @import("Textures.zig");

const log = core.log;

/// Owns the pipeline, its descriptor set layout, and the pool sets come
/// from; free with `deinit` once the GPU is done with them. Main thread only.
pub const GlassChain = @This();

pub const Error = error{GlassChainFailed} || ComputePipeline.Error;

/// The most levels a copy has.
pub const levels_max = 10;
/// The most copies with sets at once.
pub const copies_max = Textures.glass_images_max;
/// The format every copy is in, whatever the scene's.
pub const format: vk.Format = .r16g16b16a16_sfloat;

/// Must match `ChainConstants` in `shaders/glass_chain.slang`.
const Constants = extern struct {
    source: u32,
    first: u32,
    last: u32,
    depth: u32,
    offset: [2]i32,
    size: [2]i32,
    fronts: [3][4]f32,
    hidden: [3]f32,
    covers: u32,
};

/// Leaves what is before a piece of glass out of the smaller levels, so that
/// a blur read from them shows only what is behind it, up to the outlines of
/// what is before it. Plain data.
pub const Cover = struct {
    /// Planes through the piece's sides facing the eye, for a point on
    /// screen as pixel x and y, stored depth, and 1: past 0 it is before the piece.
    fronts: [3][4]f32 = @splat(@splat(0)),
    /// How much of what is before each plane is left out, 0 to 1.
    hidden: [3]f32 = @splat(0),
};

/// Pixels of a level one group of the shader takes, each way.
const tile = 32;
/// Levels one dispatch makes past its first.
const levels_per_dispatch = 5;

pipeline: ComputePipeline,
set_layout: vk.DescriptorSetLayout,
pool: vk.DescriptorPool,

/// Builds the pipeline through `cache`; `textures_layout` is the bindless
/// set's, which it reads the scene's colour through. `gpa` is only used during the call.
pub fn init(gpa: std.mem.Allocator, device: *const Device, cache: vk.PipelineCache, textures_layout: vk.DescriptorSetLayout) Error!GlassChain {
    const vkd = device.api();
    var bindings: [2]vk.DescriptorSetLayoutBinding = undefined;
    for (&bindings, 0..) |*binding, i| binding.* = .{
        .binding = @intCast(i),
        .descriptor_type = .storage_image,
        .descriptor_count = levels_max,
        .stage_flags = .{ .compute = true },
    };
    // A copy with fewer levels leaves the rest unwritten, and never reads them.
    const binding_flags: [bindings.len]vk.DescriptorBindingFlags = @splat(.{ .partially_bound = true });
    const flags_info: vk.DescriptorSetLayoutBindingFlagsCreateInfo = .{ .binding_count = binding_flags.len, .p_binding_flags = &binding_flags };
    const set_layout = vkd.createDescriptorSetLayout(&.{
        .p_next = &flags_info,
        .binding_count = bindings.len,
        .p_bindings = &bindings,
    }, null) catch |err| return failed("creating its descriptor set layout", err);
    errdefer vkd.destroyDescriptorSetLayout(set_layout, null);
    const pool_sizes = [_]vk.DescriptorPoolSize{.{ .type = .storage_image, .descriptor_count = copies_max * levels_max * bindings.len }};
    const pool = vkd.createDescriptorPool(&.{
        .flags = .{ .free_descriptor_set = true },
        .max_sets = copies_max,
        .pool_size_count = pool_sizes.len,
        .p_pool_sizes = &pool_sizes,
    }, null) catch |err| return failed("creating its descriptor pool", err);
    errdefer vkd.destroyDescriptorPool(pool, null);
    const pipeline = try ComputePipeline.init(gpa, device, cache, .{
        .spirv = &shaders.glass_chain,
        .entry = "computeMain",
        .push_constant_size = @sizeOf(Constants),
        .set_layouts = &.{ textures_layout, set_layout },
        .name = "glass chain",
    });
    return .{ .pipeline = pipeline, .set_layout = set_layout, .pool = pool };
}

pub fn deinit(chain: *GlassChain, device: *const Device) void {
    const vkd = device.api();
    chain.pipeline.deinit(device);
    vkd.destroyDescriptorPool(chain.pool, null);
    vkd.destroyDescriptorSetLayout(chain.set_layout, null);
}

/// A set naming `level_views`, one view per level of a copy, and
/// `coverage_views`, one per level of its coverage (`Copy.cover`), kept in the
/// general layout. Free with `freeSet` once the GPU is done with it.
pub fn allocSet(chain: *const GlassChain, vkd: vk.DeviceProxy, level_views: []const vk.ImageView, coverage_views: []const vk.ImageView) Error!vk.DescriptorSet {
    var set: vk.DescriptorSet = .null;
    vkd.allocateDescriptorSets(&.{
        .descriptor_pool = chain.pool,
        .descriptor_set_count = 1,
        .p_set_layouts = &.{chain.set_layout},
    }, (&set)[0..1]) catch |err| return failed("allocating a descriptor set", err);
    for ([_][]const vk.ImageView{ level_views, coverage_views }, 0..) |views, binding| {
        std.debug.assert(views.len <= levels_max);
        var infos: [levels_max]vk.DescriptorImageInfo = undefined;
        for (views, infos[0..views.len]) |view, *info| info.* = .{ .sampler = .null, .image_view = view, .image_layout = .general };
        vkd.updateDescriptorSets(&.{.{
            .dst_set = set,
            .dst_binding = @intCast(binding),
            .dst_array_element = 0,
            .descriptor_count = @intCast(views.len),
            .descriptor_type = .storage_image,
            .p_image_info = &infos,
            .p_buffer_info = &.{},
            .p_texel_buffer_view = &.{},
        }}, null);
    }
    return set;
}

pub fn freeSet(chain: *const GlassChain, vkd: vk.DeviceProxy, set: vk.DescriptorSet) void {
    vkd.freeDescriptorSets(chain.pool, &.{set}) catch |err| log.err(.render, "glass chain: freeing a descriptor set failed: {t}", .{err});
}

/// What `record` copies and halves.
pub const Copy = struct {
    /// The bindless set, holding `source`.
    textures: vk.DescriptorSet,
    /// From `allocSet`, for the copy's levels.
    set: vk.DescriptorSet,
    /// The scene's colour among the bindless textures, sampled.
    source: u32,
    /// Its depth, as `source`; kept in the copy's alpha.
    depth: u32,
    /// Of level 0.
    extent: vk.Extent2D,
    levels: u32,
    /// The pixels of level 0 drawn over since the last copy: x0, y0, x1, y1.
    dirty: [4]i32,
    /// What the smaller levels leave out; null has them hold everything, and
    /// leaves the coverage unwritten.
    cover: ?Cover = null,
};

/// Copies `copy.dirty` of the scene into level 0 and remakes what it
/// changes of the smaller levels. The copy's levels must be in the general
/// layout, ready for compute writes, and the source ready for compute reads.
pub fn record(chain: *const GlassChain, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, copy: Copy) void {
    vkd.cmdBindPipeline(command_buffer, .compute, chain.pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .compute, chain.pipeline.layout, 0, &.{ copy.textures, copy.set }, null);
    const last = copy.levels - 1;
    chain.dispatch(vkd, command_buffer, copy, 0, copy.source);
    if (last <= levels_per_dispatch) return;
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_read = true },
    });
    chain.dispatch(vkd, command_buffer, copy, levels_per_dispatch, 0);
}

/// Has groups halve the tiles of level `first` that `copy.dirty` touches,
/// copying `source` into it first unless it is 0.
fn dispatch(chain: *const GlassChain, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, copy: Copy, first: u32, source: u32) void {
    const tiles = tilesAt(copy.dirty, first);
    const cover: Cover = copy.cover orelse .{};
    const constants: Constants = .{
        .source = source,
        .depth = copy.depth,
        .first = first,
        .last = @min(first + levels_per_dispatch, copy.levels - 1),
        .offset = .{ tiles.x0 * tile, tiles.y0 * tile },
        .size = .{ @intCast(copy.extent.width), @intCast(copy.extent.height) },
        .fronts = cover.fronts,
        .hidden = cover.hidden,
        .covers = @intFromBool(copy.cover != null),
    };
    vkd.cmdPushConstants(command_buffer, chain.pipeline.layout, .{ .compute = true }, 0, @sizeOf(Constants), &constants);
    vkd.cmdDispatch(command_buffer, @intCast(tiles.x1 - tiles.x0), @intCast(tiles.y1 - tiles.y0), 1);
}

/// The tiles of level `level` holding what `dirty`, at level 0, touches.
fn tilesAt(dirty: [4]i32, level: u32) struct { x0: i32, y0: i32, x1: i32, y1: i32 } {
    const shift: u5 = @intCast(level);
    const scale = @as(i32, 1) << shift;
    return .{
        .x0 = @divFloor(@divFloor(dirty[0], scale), tile),
        .y0 = @divFloor(@divFloor(dirty[1], scale), tile),
        .x1 = @divFloor(@divFloor(dirty[2] - 1, scale), tile) + 1,
        .y1 = @divFloor(@divFloor(dirty[3] - 1, scale), tile) + 1,
    };
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "glass chain: {s} failed: {t}", .{ what, err });
    return error.GlassChainFailed;
}

test "tiles cover every pixel a rect touches, at each level" {
    const tiles = tilesAt(.{ 31, 0, 33, 64 }, 0);
    try std.testing.expectEqual(0, tiles.x0);
    try std.testing.expectEqual(2, tiles.x1);
    try std.testing.expectEqual(2, tiles.y1);
    const smaller = tilesAt(.{ 0, 0, 1280, 720 }, 5);
    try std.testing.expectEqual(2, smaller.x1);
    try std.testing.expectEqual(1, smaller.y1);
}
