//! A `LooseGroundSkin` on the GPU, and which of its pieces each sheet has.

const std = @import("std");
const vk = @import("vulkan");
const BufferUploads = @import("BufferUploads.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const LooseGroundSkin = @import("../LooseGroundSkin.zig");

/// Free with `deinit` once the GPU is done with it. Main thread only.
pub const LooseGroundSkinBuffers = @This();

gpa: std.mem.Allocator,
vertices: GpuBuffer,
/// For index fetches.
indices: GpuBuffer,
rings: GpuBuffer,
runs: GpuBuffer,
pieces: []const LooseGroundSkin.Piece,
/// As the skin has it.
by_sheet: []const u32,

/// Copies all of `skin`, which must be valid and have pieces.
pub fn init(gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads, skin: *const LooseGroundSkin) (GpuBuffer.Error || std.mem.Allocator.Error)!LooseGroundSkinBuffers {
    const pieces = try gpa.dupe(LooseGroundSkin.Piece, skin.pieces);
    errdefer gpa.free(pieces);
    const by_sheet = try gpa.dupe(u32, skin.by_sheet);
    errdefer gpa.free(by_sheet);
    var buffers: [4]GpuBuffer = undefined;
    var count: usize = 0;
    errdefer for (buffers[0..count]) |*buffer| {
        uploads.cancel(buffer.handle);
        buffer.deinit(context, allocator);
    };
    const parts = [_]struct { []const u8, vk.BufferUsageFlags, []const u8 }{
        .{ std.mem.sliceAsBytes(skin.vertices), .{}, "loose ground skin vertices" },
        .{ std.mem.sliceAsBytes(skin.indices), .{ .index_buffer = true }, "loose ground skin indices" },
        .{ std.mem.sliceAsBytes(skin.rings), .{}, "loose ground skin rings" },
        .{ std.mem.sliceAsBytes(skin.runs), .{}, "loose ground skin runs" },
    };
    for (parts) |part| {
        const bytes, const uses, const name = part;
        // Whole words are copied, and none may be empty.
        buffers[count] = try .initFor(context, allocator, @max(std.mem.alignForward(usize, bytes.len, 4), 4), .device_local, uses, name);
        count += 1;
        if (bytes.len > 0) try uploads.write(buffers[count - 1].handle, 0, bytes);
    }
    return .{ .gpa = gpa, .vertices = buffers[0], .indices = buffers[1], .rings = buffers[2], .runs = buffers[3], .pieces = pieces, .by_sheet = by_sheet };
}

pub fn deinit(skin: *LooseGroundSkinBuffers, context: *const Context, allocator: *GpuAllocator) void {
    inline for (.{ "vertices", "indices", "rings", "runs" }) |name| @field(skin, name).deinit(context, allocator);
    skin.gpa.free(skin.pieces);
    skin.gpa.free(skin.by_sheet);
}
