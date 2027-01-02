//! Memory for what the CPU writes and the GPU reads within one frame: draws,
//! vertices, constants. Each frame slot hands out pieces of its own buffers
//! until it comes round again, so nothing is freed one by one.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const DynamicBuffer = @import("DynamicBuffer.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");

/// Owns its buffers; free with `deinit` once the GPU is done with them. Main thread only.
pub const FrameArena = @This();

/// Allocation failures; the reason is logged before returning.
pub const Error = DynamicBuffer.Error || std.mem.Allocator.Error;

/// Every piece starts at a multiple of this; shaders read arrays of structs from them.
const alignment = 16;
const first_chunk_size = 256 * 1024;

/// A piece of a frame's memory, valid until its slot's next `reset`.
pub const Piece = struct {
    /// Mapped; write only, as reading it back is slow.
    bytes: []u8,
    address: vk.DeviceAddress,
    buffer: vk.Buffer,
    offset: u64,
};

const Chunk = struct {
    buffer: DynamicBuffer,
    mapped: []u8,
    address: vk.DeviceAddress,
    used: usize = 0,
};

/// More than one only until the next `reset`, which makes one as large.
const Chunks = std.ArrayList(Chunk);

gpa: std.mem.Allocator,
context: *const Context,
allocator: *GpuAllocator,
slots: [FrameSync.frames_in_flight]Chunks = @splat(.empty),
current: usize = 0,

pub fn init(gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator) FrameArena {
    return .{ .gpa = gpa, .context = context, .allocator = allocator };
}

/// Frees every buffer.
pub fn deinit(arena: *FrameArena) void {
    for (&arena.slots) |*chunks| {
        for (chunks.items) |*chunk| arena.free(chunk);
        chunks.deinit(arena.gpa);
    }
}

/// Starts handing out frame slot `slot`'s memory, which the GPU must be done with.
pub fn reset(arena: *FrameArena, slot: usize) Error!void {
    arena.current = slot;
    const chunks = &arena.slots[slot];
    if (chunks.items.len > 1) {
        var total: usize = 0;
        for (chunks.items) |*chunk| {
            total += chunk.mapped.len;
            arena.free(chunk);
        }
        chunks.clearRetainingCapacity();
        try arena.addChunk(total);
    }
    for (chunks.items) |*chunk| chunk.used = 0;
}

/// `size` bytes for this frame.
pub fn alloc(arena: *FrameArena, size: usize) Error!Piece {
    const chunks = &arena.slots[arena.current];
    if (chunks.items.len == 0 or room(chunks.items[chunks.items.len - 1]) < size) {
        const last = if (chunks.items.len == 0) first_chunk_size / 2 else chunks.items[chunks.items.len - 1].mapped.len;
        try arena.addChunk(@max(size, last * 2));
    }
    const chunk = &chunks.items[chunks.items.len - 1];
    const offset = chunk.used;
    chunk.used = @min(chunk.mapped.len, std.mem.alignForward(usize, offset + size, alignment));
    return .{ .bytes = chunk.mapped[offset..][0..size], .address = chunk.address + offset, .buffer = chunk.buffer.handle, .offset = offset };
}

/// `bytes` copied for this frame.
pub fn write(arena: *FrameArena, bytes: []const u8) Error!Piece {
    const piece = try arena.alloc(bytes.len);
    @memcpy(piece.bytes, bytes);
    return piece;
}

fn free(arena: *FrameArena, chunk: *Chunk) void {
    arena.allocator.addresses.remove(chunk.address);
    chunk.buffer.deinit(arena.context, arena.allocator);
}

fn room(chunk: Chunk) usize {
    return chunk.mapped.len - chunk.used;
}

fn addChunk(arena: *FrameArena, size: usize) Error!void {
    const chunks = &arena.slots[arena.current];
    try chunks.ensureUnusedCapacity(arena.gpa, 1);
    var buffer: DynamicBuffer = .init(.{
        .storage_buffer = true,
        .vertex_buffer = true,
        .indirect_buffer = true,
        .shader_device_address = true,
        .transfer_src = true,
        .acceleration_structure_build_input_read_only_khr = arena.context.gpu.ray_queries,
    });
    errdefer buffer.deinit(arena.context, arena.allocator);
    const mapped = try buffer.reserve(arena.context, arena.allocator, size);
    const address = arena.context.device.api().getBufferDeviceAddress(&.{ .buffer = buffer.handle });
    try arena.allocator.addresses.add(arena.gpa, "frame memory", address, mapped.len);
    chunks.appendAssumeCapacity(.{
        .buffer = buffer,
        .mapped = mapped,
        .address = address,
    });
}
