//! Pixel copies into GPU images, recorded at the start of the next frame's
//! command buffer instead of waiting for the GPU. Pixels are copied out of
//! the caller's memory when queued, staged into that frame's buffer when the
//! frame records, and land before it draws, so a texture created or changed
//! before a frame is drawn by that frame.

const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const DynamicBuffer = @import("DynamicBuffer.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const barrier = @import("barrier.zig");

/// Owns the queued pixels and one staging buffer per frame in flight; both
/// keep their largest size until `deinit`. Main thread only.
pub const UploadQueue = @This();

/// Queueing or staging failures; staging failures are logged before returning.
pub const Error = DynamicBuffer.Error || std.mem.Allocator.Error;

/// One mip level of a whole-image fill.
pub const Level = struct {
    width: u32,
    height: u32,
    /// Tightly packed rows, top row first.
    pixels: []const u8,
};

/// A rectangle of one mip level, in that level's pixels.
pub const Region = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    level: u32 = 0,

    fn overlaps(a: Region, b: Region) bool {
        return a.level == b.level and
            a.x < b.x + b.width and b.x < a.x + a.width and
            a.y < b.y + b.height and b.y < a.y + a.height;
    }
};

/// The copies into one image that share one pair of layout changes.
const Upload = struct {
    image: vk.Image,
    /// Set for the first fill of a new image, whose old contents are undefined.
    fresh: bool,
    level_count: u32,
    first_copy: u32,
    copy_count: u32,
};

/// Every queued chunk starts at a multiple of this: Vulkan wants copy
/// offsets that are multiples of both 4 and the texel block size, and BC7
/// blocks are the largest the renderer uploads.
const chunk_alignment = 16;

/// Enough levels for a 2^15-pixel image down to 1x1.
pub const max_levels = 16;

gpa: std.mem.Allocator,
pixels: std.ArrayList(u8) = .empty,
copies: std.ArrayList(vk.BufferImageCopy2) = .empty,
regions: std.ArrayList(Region) = .empty,
uploads: std.ArrayList(Upload) = .empty,
staging: [FrameSync.frames_in_flight]DynamicBuffer = @splat(.init(.{ .transfer_src = true })),

/// An empty queue; nothing is created on the GPU until the first `record`.
pub fn init(gpa: std.mem.Allocator) UploadQueue {
    return .{ .gpa = gpa };
}

/// Frees the queued pixels and the staging buffers. The GPU must be done with them.
pub fn deinit(queue: *UploadQueue, context: *const Context, allocator: *GpuAllocator) void {
    for (&queue.staging) |*buffer| buffer.deinit(context, allocator);
    queue.freeLists();
}

fn freeLists(queue: *UploadQueue) void {
    queue.pixels.deinit(queue.gpa);
    queue.copies.deinit(queue.gpa);
    queue.regions.deinit(queue.gpa);
    queue.uploads.deinit(queue.gpa);
}

/// Queues the first contents of a new `image` with `levels.len` mip levels
/// (created with `transfer_dst` usage), one entry per level.
pub fn fill(queue: *UploadQueue, image: vk.Image, levels: []const Level) Error!void {
    std.debug.assert(levels.len > 0 and levels.len <= max_levels);
    try queue.uploads.ensureUnusedCapacity(queue.gpa, 1);
    const first_copy: u32 = @intCast(queue.copies.items.len);
    errdefer queue.dropCopiesFrom(first_copy);
    for (levels, 0..) |level, i| {
        try queue.addCopy(.{ .x = 0, .y = 0, .width = level.width, .height = level.height, .level = @intCast(i) }, level.pixels);
    }
    queue.uploads.appendAssumeCapacity(.{
        .image = image,
        .fresh = true,
        .level_count = @intCast(levels.len),
        .first_copy = first_copy,
        .copy_count = @intCast(levels.len),
    });
}

/// Queues `pixels` (tightly packed rows of `region`) into an `image`
/// whose contents were filled before, with `level_count` mip levels.
pub fn update(queue: *UploadQueue, image: vk.Image, level_count: u32, region: Region, pixels: []const u8) Error!void {
    if (queue.mergeTarget(image, region)) |last| {
        try queue.addCopy(region, pixels);
        last.copy_count += 1;
        return;
    }
    try queue.uploads.ensureUnusedCapacity(queue.gpa, 1);
    const first_copy: u32 = @intCast(queue.copies.items.len);
    try queue.addCopy(region, pixels);
    queue.uploads.appendAssumeCapacity(.{
        .image = image,
        .fresh = false,
        .level_count = level_count,
        .first_copy = first_copy,
        .copy_count = 1,
    });
}

/// Drops every queued copy into `image`, so it can be destroyed before the next frame.
pub fn cancel(queue: *UploadQueue, image: vk.Image) void {
    var kept: usize = 0;
    for (queue.uploads.items) |upload| {
        if (upload.image == image) continue;
        queue.uploads.items[kept] = upload;
        kept += 1;
    }
    queue.uploads.shrinkRetainingCapacity(kept);
}

/// Stages every queued copy into frame `frame_index`'s buffer and records
/// it into `command_buffer`, leaving each image ready for fragment shaders.
/// Call after that frame's fence wait, before it draws. Empties the queue.
pub fn record(queue: *UploadQueue, context: *const Context, allocator: *GpuAllocator, command_buffer: vk.CommandBuffer, frame_index: usize) Error!void {
    defer queue.clear();
    if (queue.uploads.items.len == 0) return;
    const buffer = &queue.staging[frame_index];
    const mapped = try buffer.reserve(context, allocator, queue.pixels.items.len);
    @memcpy(mapped[0..queue.pixels.items.len], queue.pixels.items);

    const vkd = context.device.api();
    for (queue.uploads.items) |upload| {
        barrier.transition(vkd, command_buffer, upload.image, if (upload.fresh) .{
            .dst_stage_mask = .{ .copy = true },
            .dst_access_mask = .{ .transfer_write = true },
            .old_layout = .undefined,
            .new_layout = .transfer_dst_optimal,
            .level_count = upload.level_count,
        } else .{
            // Earlier frames may still be sampling the image; a write after
            // a read needs only the execution dependency.
            .src_stage_mask = .{ .fragment_shader = true },
            .dst_stage_mask = .{ .copy = true },
            .dst_access_mask = .{ .transfer_write = true },
            .old_layout = .shader_read_only_optimal,
            .new_layout = .transfer_dst_optimal,
            .level_count = upload.level_count,
        });
        const copies = queue.copies.items[upload.first_copy..][0..upload.copy_count];
        vkd.cmdCopyBufferToImage2(command_buffer, &.{
            .src_buffer = buffer.handle,
            .dst_image = upload.image,
            .dst_image_layout = .transfer_dst_optimal,
            .region_count = upload.copy_count,
            .p_regions = copies.ptr,
        });
        barrier.transition(vkd, command_buffer, upload.image, .{
            .src_stage_mask = .{ .copy = true },
            .src_access_mask = .{ .transfer_write = true },
            .dst_stage_mask = .{ .fragment_shader = true },
            .dst_access_mask = .{ .shader_sampled_read = true },
            .old_layout = .transfer_dst_optimal,
            .new_layout = .shader_read_only_optimal,
            .level_count = upload.level_count,
        });
    }
}

/// The last upload when `region` can join it: same image, already filled,
/// and no overlap with its copies, since copies in one command run in any order.
fn mergeTarget(queue: *UploadQueue, image: vk.Image, region: Region) ?*Upload {
    if (queue.uploads.items.len == 0) return null;
    const last = &queue.uploads.items[queue.uploads.items.len - 1];
    if (last.image != image or last.fresh) return null;
    for (queue.regions.items[last.first_copy..][0..last.copy_count]) |other| {
        if (region.overlaps(other)) return null;
    }
    return last;
}

fn addCopy(queue: *UploadQueue, region: Region, pixels: []const u8) Error!void {
    const offset = std.mem.alignForward(usize, queue.pixels.items.len, chunk_alignment);
    try queue.copies.ensureUnusedCapacity(queue.gpa, 1);
    try queue.regions.ensureUnusedCapacity(queue.gpa, 1);
    try queue.pixels.ensureTotalCapacity(queue.gpa, offset + pixels.len);
    queue.pixels.appendNTimesAssumeCapacity(0, offset - queue.pixels.items.len);
    queue.pixels.appendSliceAssumeCapacity(pixels);
    queue.regions.appendAssumeCapacity(region);
    queue.copies.appendAssumeCapacity(.{
        .buffer_offset = offset,
        .buffer_row_length = 0,
        .buffer_image_height = 0,
        .image_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = region.level, .base_array_layer = 0, .layer_count = 1 },
        .image_offset = .{ .x = @intCast(region.x), .y = @intCast(region.y), .z = 0 },
        .image_extent = .{ .width = region.width, .height = region.height, .depth = 1 },
    });
}

fn dropCopiesFrom(queue: *UploadQueue, first_copy: u32) void {
    queue.copies.shrinkRetainingCapacity(first_copy);
    queue.regions.shrinkRetainingCapacity(first_copy);
}

fn clear(queue: *UploadQueue) void {
    queue.pixels.clearRetainingCapacity();
    queue.copies.clearRetainingCapacity();
    queue.regions.clearRetainingCapacity();
    queue.uploads.clearRetainingCapacity();
}

const testing = std.testing;

fn testImage(id: u64) vk.Image {
    return @fromBackingInt(@intCast(id));
}

test "queued chunks start aligned and keep their bytes" {
    var queue: UploadQueue = .init(testing.allocator);
    defer queue.freeLists();
    try queue.update(testImage(1), 1, .{ .x = 0, .y = 0, .width = 3, .height = 1 }, &.{ 1, 2, 3 });
    try queue.update(testImage(1), 1, .{ .x = 3, .y = 0, .width = 2, .height = 1 }, &.{ 4, 5 });
    try testing.expectEqual(@as(u64, 0), queue.copies.items[0].buffer_offset);
    try testing.expectEqual(@as(u64, chunk_alignment), queue.copies.items[1].buffer_offset);
    try testing.expectEqualSlices(u8, &.{ 4, 5 }, queue.pixels.items[chunk_alignment..][0..2]);
}

test "updates to one image merge until they overlap" {
    var queue: UploadQueue = .init(testing.allocator);
    defer queue.freeLists();
    const pixel: [4]u8 = @splat(0);
    try queue.update(testImage(1), 1, .{ .x = 0, .y = 0, .width = 2, .height = 2 }, &pixel);
    try queue.update(testImage(1), 1, .{ .x = 2, .y = 0, .width = 2, .height = 2 }, &pixel);
    try testing.expectEqual(@as(usize, 1), queue.uploads.items.len);
    try testing.expectEqual(@as(u32, 2), queue.uploads.items[0].copy_count);

    try queue.update(testImage(1), 1, .{ .x = 1, .y = 1, .width = 2, .height = 2 }, &pixel);
    try testing.expectEqual(@as(usize, 2), queue.uploads.items.len);

    try queue.update(testImage(2), 1, .{ .x = 1, .y = 1, .width = 2, .height = 2 }, &pixel);
    try testing.expectEqual(@as(usize, 3), queue.uploads.items.len);
}

test "an update after a fill is its own upload, and the same rect on another level merges" {
    var queue: UploadQueue = .init(testing.allocator);
    defer queue.freeLists();
    const base: [16]u8 = @splat(0);
    const half: [4]u8 = @splat(0);
    try queue.fill(testImage(1), &.{ .{ .width = 2, .height = 2, .pixels = &base }, .{ .width = 1, .height = 1, .pixels = &half } });
    try testing.expect(queue.uploads.items[0].fresh);
    try testing.expectEqual(@as(u32, 2), queue.uploads.items[0].level_count);

    try queue.update(testImage(1), 2, .{ .x = 0, .y = 0, .width = 1, .height = 1 }, &half);
    try queue.update(testImage(1), 2, .{ .x = 0, .y = 0, .width = 1, .height = 1, .level = 1 }, &half);
    try testing.expectEqual(@as(usize, 2), queue.uploads.items.len);
    try testing.expect(!queue.uploads.items[1].fresh);
    try testing.expectEqual(@as(u32, 2), queue.uploads.items[1].copy_count);
}

test "cancel drops only the given image's uploads" {
    var queue: UploadQueue = .init(testing.allocator);
    defer queue.freeLists();
    const pixel: [4]u8 = @splat(0);
    try queue.update(testImage(1), 1, .{ .x = 0, .y = 0, .width = 1, .height = 1 }, &pixel);
    try queue.update(testImage(2), 1, .{ .x = 0, .y = 0, .width = 1, .height = 1 }, &pixel);
    try queue.update(testImage(1), 1, .{ .x = 0, .y = 0, .width = 1, .height = 1 }, &pixel);
    queue.cancel(testImage(1));
    try testing.expectEqual(@as(usize, 1), queue.uploads.items.len);
    try testing.expectEqual(testImage(2), queue.uploads.items[0].image);
}
