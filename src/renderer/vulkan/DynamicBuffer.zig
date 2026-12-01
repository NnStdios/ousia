//! A CPU-written buffer the GPU reads once per frame, such as a frame's
//! vertices. Mapped and coherent, so writes need no flush. Grows by
//! recreating itself, which is only safe while the GPU is not reading it.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");

const log = core.log;

/// Owns its buffer and memory; free with `deinit` once the GPU is done
/// with it. Starts empty. Main thread only.
pub const DynamicBuffer = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{BufferCreateFailed} || GpuAllocator.Error;

/// The smallest size it grows to, so the first frames do not regrow it a byte at a time.
const min_size = 64 * 1024;

usage: vk.BufferUsageFlags,
handle: vk.Buffer = .null,
memory: ?GpuAllocator.Allocation = null,
/// Bytes usable from the start of the buffer; the memory behind it may be larger.
size: u64 = 0,

/// An empty buffer for `usage`; nothing is created until `reserve`.
pub fn init(usage: vk.BufferUsageFlags) DynamicBuffer {
    return .{ .usage = usage };
}

/// Destroys the buffer and frees its memory. The GPU must be done with it.
pub fn deinit(buffer: *DynamicBuffer, context: *const Context, allocator: *GpuAllocator) void {
    if (buffer.memory) |memory| allocator.free(memory);
    if (buffer.handle != .null) context.device.api().destroyBuffer(buffer.handle, null);
    buffer.* = .init(buffer.usage);
}

/// The mapped bytes, at least `size` long. Recreates the buffer (at
/// least doubling it) when it is smaller, so the GPU must not be reading
/// it; the old contents are lost.
pub fn reserve(buffer: *DynamicBuffer, context: *const Context, allocator: *GpuAllocator, size: u64) Error![]u8 {
    if (buffer.memory) |memory| {
        if (buffer.size >= size) return memory.mapped.?[0..@intCast(buffer.size)];
    }
    const new_size = @max(size, buffer.size * 2, min_size);
    buffer.deinit(context, allocator);

    const vkd = context.device.api();
    const handle = vkd.createBuffer(&.{
        .size = new_size,
        .usage = buffer.usage,
        .sharing_mode = .exclusive,
    }, null) catch |err| return failed("creating a dynamic buffer", err);
    errdefer vkd.destroyBuffer(handle, null);
    const memory = try allocator.alloc(vkd.getBufferMemoryRequirements(handle), .host_visible);
    errdefer allocator.free(memory);
    vkd.bindBufferMemory(handle, memory.memory, memory.offset) catch |err| return failed("binding a dynamic buffer", err);
    buffer.handle = handle;
    buffer.memory = memory;
    buffer.size = new_size;
    log.debug(.render, "dynamic buffer grown to {d} KiB", .{new_size / 1024});
    return memory.mapped.?[0..@intCast(new_size)];
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "{s} failed: {t}", .{ what, err });
    return error.BufferCreateFailed;
}
