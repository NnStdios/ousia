//! Says why the GPU stopped, when it does: what the driver knows of the fault,
//! and the addresses it was at.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const GpuAddresses = @import("GpuAddresses.zig");
const Instance = @import("Instance.zig");

const log = core.log;

/// The most of each kind that are logged.
const found_max = 8;

/// Logs what the driver knows, and what lies at the addresses. Call only once the device is lost, and only
/// with `PhysicalDevice.faults`.
pub fn report(vkd: vk.DeviceProxy, addresses: *const GpuAddresses) void {
    reportFound(vkd, addresses) catch |err| log.err(.render, "asking the driver why the GPU stopped failed: {t}", .{err});
}

fn reportFound(vkd: vk.DeviceProxy, known: *const GpuAddresses) !void {
    var counts: vk.DeviceFaultCountsEXT = .{};
    _ = try vkd.getDeviceFaultInfoEXT(&counts, null);
    counts.address_info_count = @min(counts.address_info_count, found_max);
    counts.vendor_info_count = @min(counts.vendor_info_count, found_max);
    counts.vendor_binary_size = 0;
    var addresses: [found_max]vk.DeviceFaultAddressInfoEXT = undefined;
    var vendors: [found_max]vk.DeviceFaultVendorInfoEXT = undefined;
    var info: vk.DeviceFaultInfoEXT = .{ .description = @splat(0), .p_address_infos = &addresses[0], .p_vendor_infos = &vendors[0] };
    _ = try vkd.getDeviceFaultInfoEXT(&counts, &info);
    log.err(.render, "why the GPU stopped: '{s}'", .{Instance.cName(&info.description)});
    for (addresses[0..counts.address_info_count]) |*address| {
        log.err(.render, "at address 0x{x} (to within 0x{x}): {t}", .{ address.reported_address, address.address_precision, address.address_type });
        if (address.address_type == .read_invalid_khr or address.address_type == .write_invalid_khr)
            log.err(.render, "that is {f}", .{known.find(address.reported_address)});
    }
    for (vendors[0..counts.vendor_info_count]) |*vendor| {
        log.err(.render, "the driver adds: '{s}' (code 0x{x}, data 0x{x})", .{ Instance.cName(&vendor.description), vendor.vendor_fault_code, vendor.vendor_fault_data });
    }
}
