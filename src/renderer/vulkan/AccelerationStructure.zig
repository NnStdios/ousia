//! A structure rays are traced through: the triangles of one mesh, or
//! where such meshes are in a scene.

const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");

const log = core.log;

/// Owns its memory; free with `deinit` once the GPU is done with it.
pub const AccelerationStructure = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{AccelerationStructureCreateFailed} || GpuBuffer.Error;

handle: vk.AccelerationStructureKHR,
buffer: GpuBuffer,
/// What an instance or a shader names it by.
address: vk.DeviceAddress,
/// Bytes.
size: u64,

/// One of `size` bytes, as `vkGetAccelerationStructureBuildSizesKHR` gave, not built yet.
pub fn init(context: *const Context, allocator: *GpuAllocator, kind: vk.AccelerationStructureTypeKHR, size: u64) Error!AccelerationStructure {
    const vkd = context.device.api();
    var buffer: GpuBuffer = try .initFor(context, allocator, size, .device_local, .{ .acceleration_structure_storage_khr = true }, "ray tracing");
    errdefer buffer.deinit(context, allocator);
    const handle = vkd.createAccelerationStructureKHR(&.{ .buffer = buffer.handle, .offset = 0, .size = size, .type = kind }, null) catch |err| {
        log.err(.render, "creating a ray tracing structure failed: {t}", .{err});
        return error.AccelerationStructureCreateFailed;
    };
    return .{
        .handle = handle,
        .buffer = buffer,
        .address = vkd.getAccelerationStructureDeviceAddressKHR(&.{ .acceleration_structure = handle }),
        .size = size,
    };
}

pub fn deinit(structure: *AccelerationStructure, context: *const Context, allocator: *GpuAllocator) void {
    context.device.api().destroyAccelerationStructureKHR(structure.handle, null);
    structure.buffer.deinit(context, allocator);
}
