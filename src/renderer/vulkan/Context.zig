//! Everything the Vulkan backend needs before it can draw: the instance,
//! the chosen GPU, and the logical device, created and destroyed in order.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const vk = @import("vulkan");
const Instance = @import("Instance.zig");
const PhysicalDevice = @import("PhysicalDevice.zig");
const Device = @import("Device.zig");
const VulkanHost = @import("../VulkanHost.zig");

const log = core.log;

/// Heap-allocated so the Vulkan dispatch tables never move; create with
/// `create`, free with `destroy`. Main thread only.
pub const Context = @This();

/// Startup failures; the reason is logged before returning.
pub const Error = Instance.Error || PhysicalDevice.Error || Device.Error;

instance: Instance,
gpu: PhysicalDevice,
device: Device,

/// Brings Vulkan up for `app_name` on the best GPU and logs which one.
/// `library` must outlive the context; `gpa` owns the context itself. A
/// `host` makes the instance and device and picks the GPU instead.
pub fn create(gpa: std.mem.Allocator, library: *const platform.VulkanLibrary, app_name: [:0]const u8, host: ?VulkanHost) Error!*Context {
    const context = try gpa.create(Context);
    errdefer gpa.destroy(context);
    context.instance = try .init(gpa, library, app_name, host);
    errdefer context.instance.deinit();
    context.gpu = try .select(gpa, &context.instance, library, host);
    context.device = try .init(&context.instance, &context.gpu, host);
    logGpu(&context.gpu);
    return context;
}

/// Destroys the device and instance, then frees the context.
pub fn destroy(context: *Context, gpa: std.mem.Allocator) void {
    context.device.deinit();
    context.instance.deinit();
    gpa.destroy(context);
}

fn logGpu(gpu: *const PhysicalDevice) void {
    const props = &gpu.properties;
    const api_version: vk.Version = @bitCast(props.api_version);
    var driver_buf: [32]u8 = undefined;
    log.info(.render, "GPU: {s} ({t}, Vulkan {d}.{d}.{d}, driver {s})", .{
        gpu.name(),
        props.device_type,
        api_version.major,
        api_version.minor,
        api_version.patch,
        driverVersion(&driver_buf, props.vendor_id, props.driver_version),
    });
    log.info(.render, "ray tracing: {s}", .{if (gpu.ray_queries) "supported" else "not supported"});
    if (gpu.queues.graphics == gpu.queues.present) {
        log.info(.render, "queues: graphics and present on family {d}", .{gpu.queues.graphics});
    } else {
        log.info(.render, "queues: graphics on family {d}, present on family {d}", .{ gpu.queues.graphics, gpu.queues.present });
    }
}

const vendor_nvidia = 0x10de;

/// NVIDIA packs its driver version 10.8.8.6 bits; others use Vulkan's encoding.
/// `buf` of 32 bytes holds any three u32s with dots, so bufPrint cannot fail.
fn driverVersion(buf: *[32]u8, vendor_id: u32, raw: u32) []const u8 {
    if (vendor_id == vendor_nvidia) {
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}", .{ raw >> 22, (raw >> 14) & 0xff, (raw >> 6) & 0xff }) catch unreachable;
    }
    const version: vk.Version = @bitCast(raw);
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}", .{ version.major, version.minor, version.patch }) catch unreachable;
}

test "driverVersion decodes NVIDIA and standard encodings" {
    var buf: [32]u8 = undefined;
    const nvidia: u32 = (615 << 22) | (78 << 14) | (8 << 6);
    try std.testing.expectEqualStrings("615.78.8", driverVersion(&buf, vendor_nvidia, nvidia));
    try std.testing.expectEqualStrings("24.1.3", driverVersion(&buf, 0x1002, vk.makeApiVersion(0, 24, 1, 3).toU32()));
}
