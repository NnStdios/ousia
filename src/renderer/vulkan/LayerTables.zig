//! The tables OpenPBR's coat and fuzz read (`openpbr_tables.zig`), in one
//! device-local buffer made at startup, which shaders read through
//! `Scene.layer_tables`.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const BufferUploads = @import("BufferUploads.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const openpbr_tables = @import("../openpbr_tables.zig");

const log = core.log;

/// Owns the buffer; free with `destroy` once the GPU is done with it. Main thread only.
pub const LayerTables = @This();

pub const Error = error{LayerTablesFailed} || BufferUploads.Error || GpuAllocator.Error;

/// Must match `LayerTables` in `shaders/openpbr_layers.slang`.
pub const Addresses = extern struct {
    coat: vk.DeviceAddress = 0,
    fuzz: vk.DeviceAddress = 0,
};

buffer: vk.Buffer,
allocation: GpuAllocator.Allocation,
addresses: Addresses,

/// Parses the tables and queues them into a new buffer through `uploads`,
/// so the next frame recorded may read them. `gpa` is only used while parsing.
pub fn create(gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads) Error!LayerTables {
    const coat = try gpa.create(openpbr_tables.Coat);
    defer gpa.destroy(coat);
    const fuzz = try gpa.create(openpbr_tables.Fuzz);
    defer gpa.destroy(fuzz);
    openpbr_tables.parseCoat(coat) catch |err| return failed("parsing the coat table", err);
    openpbr_tables.parseFuzz(fuzz) catch |err| return failed("parsing the fuzz table", err);
    const coat_bytes = std.mem.asBytes(coat);
    const fuzz_offset = coat_bytes.len;

    const vkd = context.device.api();
    const buffer = vkd.createBuffer(&.{
        .size = fuzz_offset + @sizeOf(openpbr_tables.Fuzz),
        .usage = .{ .storage_buffer = true, .transfer_dst = true, .shader_device_address = true },
        .sharing_mode = .exclusive,
    }, null) catch |err| return failed("creating the layer table buffer", err);
    errdefer vkd.destroyBuffer(buffer, null);
    const allocation = try allocator.alloc(vkd.getBufferMemoryRequirements(buffer), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindBufferMemory(buffer, allocation.memory, allocation.offset) catch |err| return failed("binding the layer table memory", err);
    try uploads.write(buffer, 0, coat_bytes);
    errdefer uploads.cancel(buffer);
    try uploads.write(buffer, fuzz_offset, std.mem.asBytes(fuzz));
    const address = vkd.getBufferDeviceAddress(&.{ .buffer = buffer });
    return .{ .buffer = buffer, .allocation = allocation, .addresses = .{ .coat = address, .fuzz = address + fuzz_offset } };
}

pub fn destroy(tables: *LayerTables, context: *const Context, allocator: *GpuAllocator) void {
    context.device.api().destroyBuffer(tables.buffer, null);
    allocator.free(tables.allocation);
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "{s} failed: {t}", .{ what, err });
    return if (err == error.OutOfMemory) error.OutOfMemory else error.LayerTablesFailed;
}
