//! A buffer of one size that shaders reach through its device address.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");

const log = core.log;

/// Owns its memory; free with `deinit` once the GPU is done with it.
pub const GpuBuffer = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{BufferCreateFailed} || GpuAllocator.Error;

handle: vk.Buffer,
allocation: GpuAllocator.Allocation,
address: vk.DeviceAddress,

/// `size` bytes of `memory`, for shaders, copies both ways, and indirect
/// draws and dispatches, holding nothing yet. `name` is for the log, and lives as long as the program.
pub fn init(context: *const Context, allocator: *GpuAllocator, size: u64, memory: GpuAllocator.Usage, name: []const u8) Error!GpuBuffer {
    return .initFor(context, allocator, size, memory, .{}, name);
}

/// As `init`, for `uses` too.
pub fn initFor(context: *const Context, allocator: *GpuAllocator, size: u64, memory: GpuAllocator.Usage, uses: vk.BufferUsageFlags, name: []const u8) Error!GpuBuffer {
    const vkd = context.device.api();
    const usage: vk.BufferUsageFlags = .{ .storage_buffer = true, .indirect_buffer = true, .transfer_src = true, .transfer_dst = true, .shader_device_address = true };
    const handle = vkd.createBuffer(&.{
        .size = size,
        .usage = usage.merge(uses),
        .sharing_mode = .exclusive,
    }, null) catch |err| return failed("creating", name, err);
    errdefer vkd.destroyBuffer(handle, null);
    const allocation = try allocator.alloc(vkd.getBufferMemoryRequirements(handle), memory);
    errdefer allocator.free(allocation);
    vkd.bindBufferMemory(handle, allocation.memory, allocation.offset) catch |err| return failed("binding the memory of", name, err);
    const address = vkd.getBufferDeviceAddress(&.{ .buffer = handle });
    try allocator.addresses.add(allocator.gpa, name, address, size);
    return .{ .handle = handle, .allocation = allocation, .address = address };
}

pub fn deinit(buffer: *GpuBuffer, context: *const Context, allocator: *GpuAllocator) void {
    allocator.addresses.remove(buffer.address);
    context.device.api().destroyBuffer(buffer.handle, null);
    allocator.free(buffer.allocation);
}

fn failed(what: []const u8, name: []const u8, err: anyerror) Error {
    log.err(.render, "{s} the {s} buffer failed: {t}", .{ what, name, err });
    return error.BufferCreateFailed;
}
