//! The small images that tell the GPU how large to shade fragments in each
//! part of a target (`CoarseShading`, `VK_KHR_fragment_shading_rate`), one per
//! way of doing so and size of target.

const std = @import("std");
const vk = @import("vulkan");
const barrier = @import("barrier.zig");
const CoarseShading = @import("../CoarseShading.zig");
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const PassImage = @import("PassImage.zig");

/// Owns the images; free with `deinit` once the GPU is done with them. Main thread only.
pub const ShadingRates = @This();

pub const Error = PassImage.Error || FrameArena.Error;

/// Frames an image goes unused before it is freed, at least those in flight.
const unused_frames_max = 100;

const Rates = struct {
    coarse: CoarseShading,
    target: vk.Extent2D,
    image: PassImage,
    /// Frames submitted when it was last part of one.
    used_at: u64,
};

gpa: std.mem.Allocator,
rates: std.ArrayList(Rates) = .empty,

pub fn init(gpa: std.mem.Allocator) ShadingRates {
    return .{ .gpa = gpa };
}

/// Frees every image.
pub fn deinit(rates: *ShadingRates, context: *const Context, allocator: *GpuAllocator) void {
    for (rates.rates.items) |*one| one.image.deinit(context, allocator);
    rates.rates.deinit(rates.gpa);
}

/// Frees what no frame used for a while, `submitted` frames in. Call after
/// waiting for the fence of the frame about to be recorded.
pub fn freeUnused(rates: *ShadingRates, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    comptime std.debug.assert(unused_frames_max >= FrameSync.frames_in_flight);
    var i: usize = 0;
    while (i < rates.rates.items.len) {
        const one = &rates.rates.items[i];
        if (one.used_at + unused_frames_max > submitted) {
            i += 1;
            continue;
        }
        one.image.deinit(context, allocator);
        _ = rates.rates.swapRemove(i);
    }
}

/// What to begin a rendering into a target of `extent` with, to shade it as
/// `coarse` says; null where the GPU cannot. Records what fills the image the
/// first time, so call it outside any rendering.
pub fn get(rates: *ShadingRates, context: *const Context, allocator: *GpuAllocator, arena: *FrameArena, command_buffer: vk.CommandBuffer, coarse: CoarseShading, extent: vk.Extent2D, submitted: u64) Error!?vk.RenderingFragmentShadingRateAttachmentInfoKHR {
    const tile = context.device.shading_rate_tile orelse return null;
    for (rates.rates.items) |*one| {
        if (!std.meta.eql(one.coarse, coarse) or !std.meta.eql(one.target, extent)) continue;
        one.used_at = submitted;
        return attachment(one.image.view, tile);
    }
    try rates.rates.ensureUnusedCapacity(rates.gpa, 1);
    const tiles: vk.Extent2D = .{ .width = tilesOver(extent.width, tile.width), .height = tilesOver(extent.height, tile.height) };
    const piece = try arena.alloc(@as(usize, tiles.width) * tiles.height);
    fill(piece.bytes, tiles, tile, extent, coarse);
    const image: PassImage = try .init(context, allocator, .{
        .extent = tiles,
        .format = .r8_uint,
        .usage = .{ .fragment_shading_rate_attachment_khr = true, .transfer_dst = true },
        .slot = 0, // no shader reads it
        .pass = "coarse shading",
    });
    rates.rates.appendAssumeCapacity(.{ .coarse = coarse, .target = extent, .image = image, .used_at = submitted });
    copy(context.device.api(), command_buffer, piece, image.handle, tiles);
    return attachment(image.view, tile);
}

fn attachment(view: vk.ImageView, tile: vk.Extent2D) vk.RenderingFragmentShadingRateAttachmentInfoKHR {
    return .{ .image_view = view, .image_layout = .fragment_shading_rate_attachment_optimal_khr, .shading_rate_attachment_texel_size = tile };
}

fn tilesOver(pixels: u32, tile: u32) u32 {
    return std.math.divCeil(u32, pixels, tile) catch unreachable; // no tile is empty
}

fn fill(texels: []u8, tiles: vk.Extent2D, tile: vk.Extent2D, extent: vk.Extent2D, coarse: CoarseShading) void {
    for (0..tiles.height) |row| for (0..tiles.width) |column| {
        const doublings = coarse.doublings(.{ middleOf(column, tile.width, extent.width), middleOf(row, tile.height, extent.height) });
        texels[row * tiles.width + column] = encoded(doublings);
    };
}

fn middleOf(index: usize, tile: u32, pixels: u32) f32 {
    return (@as(f32, @floatFromInt(index)) + 0.5) * @as(f32, @floatFromInt(tile)) / @as(f32, @floatFromInt(pixels));
}

/// The logarithms of a fragment's height and width, two bits each, as Vulkan reads them.
fn encoded(doublings: u2) u8 {
    return @as(u8, doublings) << 2 | doublings;
}

fn copy(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, piece: FrameArena.Piece, image: vk.Image, tiles: vk.Extent2D) void {
    barrier.transition(vkd, command_buffer, image, .{
        .dst_stage_mask = .{ .all_transfer = true },
        .dst_access_mask = .{ .transfer_write = true },
        .old_layout = .undefined,
        .new_layout = .transfer_dst_optimal,
    });
    vkd.cmdCopyBufferToImage(command_buffer, piece.buffer, image, .transfer_dst_optimal, &.{.{
        .buffer_offset = piece.offset,
        .buffer_row_length = 0,
        .buffer_image_height = 0,
        .image_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 },
        .image_offset = .{ .x = 0, .y = 0, .z = 0 },
        .image_extent = .{ .width = tiles.width, .height = tiles.height, .depth = 1 },
    }});
    barrier.transition(vkd, command_buffer, image, .{
        .src_stage_mask = .{ .all_transfer = true },
        .src_access_mask = .{ .transfer_write = true },
        .dst_stage_mask = .{ .fragment_shading_rate_attachment_khr = true },
        .dst_access_mask = .{ .fragment_shading_rate_attachment_read_khr = true },
        .old_layout = .transfer_dst_optimal,
        .new_layout = .fragment_shading_rate_attachment_optimal_khr,
    });
}

test "each tile says how large its fragments are" {
    var texels: [4 * 2]u8 = undefined;
    // A wide target whose last column of tiles hangs over its edge.
    fill(&texels, .{ .width = 4, .height = 2 }, .{ .width = 16, .height = 16 }, .{ .width = 56, .height = 32 }, .{ .tangents = .{ 1.75, 1 }, .half_degrees = 35, .quarter_degrees = 55 });
    try std.testing.expectEqualSlices(u8, &.{ 0b0101, 0, 0b0101, 0b1010, 0b0101, 0, 0b0101, 0b1010 }, &texels);
}
