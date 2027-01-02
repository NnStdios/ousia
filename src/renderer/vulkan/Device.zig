//! The logical device on the chosen GPU, with dynamic rendering,
//! synchronization2, bindless textures, buffer device addresses,
//! swapchains, and ray queries where the GPU has them enabled, and its graphics and present queues.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Instance = @import("Instance.zig");
const PhysicalDevice = @import("PhysicalDevice.zig");
const VulkanHost = @import("../VulkanHost.zig");

const log = core.log;

/// Owns the `VkDevice`; free with `deinit` after every object created
/// from it and before the `Instance`. Must not move once a proxy from
/// `api` is in use. Main thread only.
pub const Device = @This();

/// Startup failures; the reason is logged before returning.
pub const Error = error{DeviceCreateFailed};

wrapper: vk.DeviceWrapper,
handle: vk.Device,
graphics_queue: vk.Queue,
/// The same queue as `graphics_queue` when one family does both.
present_queue: vk.Queue,
/// `PhysicalDevice.shading_rate_tile` where it is used. Only a headset wants
/// it, so on a device of our own no pipeline is built for it.
shading_rate_tile: ?vk.Extent2D,
/// As `PhysicalDevice.tessellation`.
tessellation: bool,

/// Creates the device, through `host` if there is one, and fetches queue 0 of each needed family.
pub fn init(instance: *const Instance, gpu: *const PhysicalDevice, host: ?VulkanHost) Error!Device {
    const priority = [_]f32{1.0};
    const families = gpu.queues;
    const queue_infos = [_]vk.DeviceQueueCreateInfo{
        .{ .queue_family_index = families.graphics, .queue_count = 1, .p_queue_priorities = &priority },
        .{ .queue_family_index = families.present, .queue_count = 1, .p_queue_priorities = &priority },
    };
    const queue_count: u32 = if (families.graphics == families.present) 1 else 2;

    var acceleration_structure: vk.PhysicalDeviceAccelerationStructureFeaturesKHR = .{ .acceleration_structure = .true };
    var ray_query: vk.PhysicalDeviceRayQueryFeaturesKHR = .{ .p_next = &acceleration_structure, .ray_query = .true };
    var faults: vk.PhysicalDeviceFaultFeaturesEXT = .{ .p_next = if (gpu.ray_queries) &ray_query else null, .device_fault = .true };
    const shading_rate_tile = if (host == null) null else gpu.shading_rate_tile;
    var shading_rates: vk.PhysicalDeviceFragmentShadingRateFeaturesKHR = .{ .p_next = if (gpu.faults) &faults else faults.p_next, .pipeline_fragment_shading_rate = .true, .attachment_fragment_shading_rate = .true };
    var vulkan13: vk.PhysicalDeviceVulkan13Features = .{ .p_next = if (shading_rate_tile != null) &shading_rates else shading_rates.p_next, .dynamic_rendering = .true, .synchronization_2 = .true };
    var buffer_device_address: vk.PhysicalDeviceBufferDeviceAddressFeatures = .{ .p_next = &vulkan13, .buffer_device_address = .true };
    var descriptor_indexing = PhysicalDevice.bindless_features;
    descriptor_indexing.p_next = &buffer_device_address;
    const features: vk.PhysicalDeviceFeatures2 = .{ .p_next = &descriptor_indexing, .features = .{ .texture_compression_bc = .true, .shader_clip_distance = .true, .tessellation_shader = if (gpu.tessellation) .true else .false, .shader_storage_image_extended_formats = .true, .sampler_anisotropy = .true, .dual_src_blend = .true, .multi_draw_indirect = .true, .draw_indirect_first_instance = .true, .shader_sampled_image_array_dynamic_indexing = .true } };
    var extensions_buffer: [4 + PhysicalDevice.ray_query_extensions.len][*:0]const u8 = undefined;
    var extensions: std.ArrayList([*:0]const u8) = .initBuffer(&extensions_buffer);
    extensions.appendAssumeCapacity(vk.device_extensions.khr_swapchain.name);
    if (gpu.ray_queries) extensions.appendSliceAssumeCapacity(&PhysicalDevice.ray_query_extensions);
    if (gpu.checkpoints) extensions.appendAssumeCapacity(vk.device_extensions.nv_device_diagnostic_checkpoints.name);
    if (gpu.faults) extensions.appendAssumeCapacity(vk.device_extensions.ext_device_fault.name);
    if (shading_rate_tile != null) extensions.appendAssumeCapacity(vk.device_extensions.khr_fragment_shading_rate.name);

    const create_info: vk.DeviceCreateInfo = .{
        .p_next = &features,
        .queue_create_info_count = queue_count,
        .p_queue_create_infos = &queue_infos,
        .enabled_extension_count = @intCast(extensions.items.len),
        .pp_enabled_extension_names = extensions.items.ptr,
    };
    const handle = (if (host) |creator| createThrough(creator, gpu, &create_info) else instance.api().createDevice(gpu.handle, &create_info, null)) catch |err| {
        log.err(.render, "vkCreateDevice failed on {s}: {t}", .{ gpu.name(), err });
        return error.DeviceCreateFailed;
    };

    const wrapper = vk.DeviceWrapper.load(handle, instance.wrapper.dispatch.vkGetDeviceProcAddr.?);
    return .{
        .wrapper = wrapper,
        .handle = handle,
        .graphics_queue = wrapper.getDeviceQueue(handle, families.graphics, 0),
        .present_queue = wrapper.getDeviceQueue(handle, families.present, 0),
        .shading_rate_tile = shading_rate_tile,
        .tessellation = gpu.tessellation,
    };
}

fn createThrough(host: VulkanHost, gpu: *const PhysicalDevice, create_info: *const vk.DeviceCreateInfo) error{HostFailed}!vk.Device {
    var handle: usize = 0;
    const result = host.createDevice(host.ctx, @intFromPtr(gpu.handle), create_info, &handle);
    if (result == 0 and handle != 0) return @ptrFromInt(handle);
    log.err(.render, "the headset's vkCreateDevice returned {d}", .{result});
    return error.HostFailed;
}

/// Waits for the GPU to finish all work, then destroys the device.
pub fn deinit(device: *Device) void {
    const vkd = device.api();
    vkd.deviceWaitIdle() catch |err| log.warn(.render, "vkDeviceWaitIdle failed during shutdown: {t}", .{err});
    vkd.destroyDevice(null);
}

/// Device-level Vulkan calls bound to this device.
pub fn api(device: *const Device) vk.DeviceProxy {
    return .init(device.handle, &device.wrapper);
}
