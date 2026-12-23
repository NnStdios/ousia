//! Buffers replaced while frames in flight may still use them.

const std = @import("std");
const Context = @import("Context.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");

/// Owns the buffers handed to it; free with `deinit` once the GPU is done
/// with them. Main thread only.
pub const RetiredBuffers = @This();

const Retired = struct {
    buffer: GpuBuffer,
    /// Frames submitted when it was last wanted.
    at: u64,
};

list: std.ArrayList(Retired) = .empty,

pub fn deinit(retired: *RetiredBuffers, gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator) void {
    for (retired.list.items) |*entry| entry.buffer.deinit(context, allocator);
    retired.list.deinit(gpa);
}

/// Makes room for `count` more `add`s.
pub fn reserve(retired: *RetiredBuffers, gpa: std.mem.Allocator, count: usize) std.mem.Allocator.Error!void {
    try retired.list.ensureUnusedCapacity(gpa, count);
}

/// Takes `buffer`, last wanted `submitted` frames in; `reserve` first.
pub fn add(retired: *RetiredBuffers, buffer: GpuBuffer, submitted: u64) void {
    retired.list.appendAssumeCapacity(.{ .buffer = buffer, .at = submitted });
}

/// Frees those no frame in flight uses any more, `submitted` frames in.
pub fn collect(retired: *RetiredBuffers, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    var kept: usize = 0;
    for (retired.list.items) |*entry| {
        if (FrameSync.isRetired(entry.at, submitted)) {
            entry.buffer.deinit(context, allocator);
        } else {
            retired.list.items[kept] = entry.*;
            kept += 1;
        }
    }
    retired.list.shrinkRetainingCapacity(kept);
}
