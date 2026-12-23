//! GPU resources replaced while frames in flight may still use them.

const std = @import("std");
const Context = @import("Context.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");

/// Owns the resources handed to it, `Resource` being one with a
/// `deinit(context, allocator)`; free with `deinit` once the GPU is done
/// with them. Main thread only.
pub fn Retired(comptime Resource: type) type {
    return struct {
        const List = @This();

        const Entry = struct {
            resource: Resource,
            /// Frames submitted when it was last wanted.
            at: u64,
        };

        list: std.ArrayList(Entry) = .empty,

        pub fn deinit(retired: *List, gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator) void {
            for (retired.list.items) |*entry| entry.resource.deinit(context, allocator);
            retired.list.deinit(gpa);
        }

        /// Makes room for `count` more `add`s.
        pub fn reserve(retired: *List, gpa: std.mem.Allocator, count: usize) std.mem.Allocator.Error!void {
            try retired.list.ensureUnusedCapacity(gpa, count);
        }

        /// Takes `resource`, last wanted `submitted` frames in; `reserve` first.
        pub fn add(retired: *List, resource: Resource, submitted: u64) void {
            retired.list.appendAssumeCapacity(.{ .resource = resource, .at = submitted });
        }

        /// Frees those no frame in flight uses any more, `submitted` frames in.
        pub fn collect(retired: *List, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
            var kept: usize = 0;
            for (retired.list.items) |*entry| {
                if (FrameSync.isRetired(entry.at, submitted)) {
                    entry.resource.deinit(context, allocator);
                } else {
                    retired.list.items[kept] = entry.*;
                    kept += 1;
                }
            }
            retired.list.shrinkRetainingCapacity(kept);
        }
    };
}
