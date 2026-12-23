//! Byte copies into device-local buffers, recorded at the start of the next
//! frame's command buffer instead of waiting for the GPU. Bytes are copied
//! out of the caller's memory when queued, staged into that frame's buffer
//! when the frame records, and land before it draws, so a buffer filled
//! before a frame is drawn by that frame.

const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const DynamicBuffer = @import("DynamicBuffer.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const barrier = @import("barrier.zig");

/// Owns the queued bytes and one staging buffer per frame in flight; both
/// keep their largest size until `deinit`. Main thread only.
pub const BufferUploads = @This();

/// Queueing or staging failures; staging failures are logged before returning.
pub const Error = DynamicBuffer.Error || std.mem.Allocator.Error;

const Copy = struct {
    buffer: vk.Buffer,
    region: vk.BufferCopy2,
};

/// Queued chunks start at a multiple of this, so staging reads stay aligned.
const chunk_alignment = 16;

gpa: std.mem.Allocator,
bytes: std.ArrayList(u8) = .empty,
copies: std.ArrayList(Copy) = .empty,
staging: [FrameSync.frames_in_flight]DynamicBuffer = @splat(.init(.{ .transfer_src = true })),

/// An empty queue; nothing is created on the GPU until the first `record`.
pub fn init(gpa: std.mem.Allocator) BufferUploads {
    return .{ .gpa = gpa };
}

/// Frees the queued bytes and the staging buffers. The GPU must be done with them.
pub fn deinit(uploads: *BufferUploads, context: *const Context, allocator: *GpuAllocator) void {
    for (&uploads.staging) |*buffer| buffer.deinit(context, allocator);
    uploads.freeLists();
}

fn freeLists(uploads: *BufferUploads) void {
    uploads.bytes.deinit(uploads.gpa);
    uploads.copies.deinit(uploads.gpa);
}

/// Queues `data` into `buffer` (created with `transfer_dst` usage) at
/// byte `offset`. Copies into one buffer must not overlap before a `record`.
pub fn write(uploads: *BufferUploads, buffer: vk.Buffer, offset: u64, data: []const u8) std.mem.Allocator.Error!void {
    const start = std.mem.alignForward(usize, uploads.bytes.items.len, chunk_alignment);
    try uploads.copies.ensureUnusedCapacity(uploads.gpa, 1);
    try uploads.bytes.ensureTotalCapacity(uploads.gpa, start + data.len);
    uploads.bytes.appendNTimesAssumeCapacity(0, start - uploads.bytes.items.len);
    uploads.bytes.appendSliceAssumeCapacity(data);
    uploads.copies.appendAssumeCapacity(.{ .buffer = buffer, .region = .{
        .src_offset = start,
        .dst_offset = offset,
        .size = data.len,
    } });
}

/// Drops every queued copy into `buffer`, so it can be destroyed before the next frame.
pub fn cancel(uploads: *BufferUploads, buffer: vk.Buffer) void {
    var kept: usize = 0;
    for (uploads.copies.items) |copy| {
        if (copy.buffer == buffer) continue;
        uploads.copies.items[kept] = copy;
        kept += 1;
    }
    uploads.copies.shrinkRetainingCapacity(kept);
}

/// Stages every queued copy into frame `frame_index`'s buffer and records
/// it into `command_buffer`, made visible to index fetches, shader reads,
/// and builds of ray tracing structures. Call after that frame's fence wait, before it draws. Empties the queue.
pub fn record(uploads: *BufferUploads, context: *const Context, allocator: *GpuAllocator, command_buffer: vk.CommandBuffer, frame_index: usize) Error!void {
    defer uploads.clear();
    if (uploads.copies.items.len == 0) return;
    const staging = &uploads.staging[frame_index];
    const mapped = try staging.reserve(context, allocator, uploads.bytes.items.len);
    @memcpy(mapped[0..uploads.bytes.items.len], uploads.bytes.items);

    const vkd = context.device.api();
    for (uploads.copies.items) |*copy| {
        vkd.cmdCopyBuffer2(command_buffer, &.{
            .src_buffer = staging.handle,
            .dst_buffer = copy.buffer,
            .region_count = 1,
            .p_regions = @ptrCast(&copy.region),
        });
    }
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .copy = true },
        .src_access_mask = .{ .transfer_write = true },
        .dst_stage_mask = .{
            .index_input = true,
            .vertex_shader = true,
            .compute_shader = true,
            .fragment_shader = context.gpu.ray_queries,
            .acceleration_structure_build_khr = context.gpu.ray_queries,
        },
        .dst_access_mask = .{ .index_read = true, .shader_storage_read = true, .shader_read = context.gpu.ray_queries },
    });
}

fn clear(uploads: *BufferUploads) void {
    uploads.bytes.clearRetainingCapacity();
    uploads.copies.clearRetainingCapacity();
}

const testing = std.testing;

fn testBuffer(id: u64) vk.Buffer {
    return @fromBackingInt(@intCast(id));
}

test "queued chunks start aligned, keep their bytes, and cancel drops one buffer's copies" {
    var uploads: BufferUploads = .init(testing.allocator);
    defer uploads.freeLists();
    try uploads.write(testBuffer(1), 0, &.{ 1, 2, 3 });
    try uploads.write(testBuffer(2), 64, &.{ 4, 5 });
    try uploads.write(testBuffer(1), 8, &.{6});
    const second = uploads.copies.items[1].region;
    try testing.expectEqual(@as(u64, chunk_alignment), second.src_offset);
    try testing.expectEqual(@as(u64, 64), second.dst_offset);
    try testing.expectEqualSlices(u8, &.{ 4, 5 }, uploads.bytes.items[chunk_alignment..][0..2]);

    uploads.cancel(testBuffer(1));
    try testing.expectEqual(@as(usize, 1), uploads.copies.items.len);
    try testing.expectEqual(testBuffer(2), uploads.copies.items[0].buffer);
}
