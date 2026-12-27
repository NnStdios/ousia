//! The headset and the software that runs it (the OpenXR runtime), as found
//! at startup. The runtime wants to make the Vulkan objects a game draws with
//! itself, so this comes before the renderer, and `Session` after it.

const std = @import("std");
const core = @import("core");
const xr = @import("openxr.zig");

const c = xr.c;
const log = core.log;

/// Free with `deinit`, after everything made with it. Main thread only.
pub const Headset = @This();

/// Why there is none to play on; the reason is logged.
pub const Error = error{
    /// No OpenXR runtime is installed, or it does not answer.
    NoRuntime,
    /// The runtime runs, but no headset is connected to it.
    NoHeadset,
    /// It cannot show what the renderer draws.
    Unsupported,
} || xr.Error || std.mem.Allocator.Error;

/// What the runtime has beyond the core of OpenXR, used where it is there.
pub const Extras = struct {
    hand_tracking: bool = false,
    refresh_rate: bool = false,
    local_floor: bool = false,
    visibility_mask: bool = false,
};

const HandTrackingFunctions = struct {
    create: c.PFN_xrCreateHandTrackerEXT,
    destroy: c.PFN_xrDestroyHandTrackerEXT,
    locate: c.PFN_xrLocateHandJointsEXT,
};

const RefreshRateFunctions = struct {
    list: c.PFN_xrEnumerateDisplayRefreshRatesFB,
    request: c.PFN_xrRequestDisplayRefreshRateFB,
};

const VulkanFunctions = struct {
    requirements: c.PFN_xrGetVulkanGraphicsRequirements2KHR,
    create_instance: c.PFN_xrCreateVulkanInstanceKHR,
    gpu: c.PFN_xrGetVulkanGraphicsDevice2KHR,
    create_device: c.PFN_xrCreateVulkanDeviceKHR,
};

instance: c.XrInstance,
system: c.XrSystemId,
vulkan: VulkanFunctions,
/// Of the Vulkan instance created.
get_instance_proc_addr: c.PFN_vkGetInstanceProcAddr = null,
/// Null when the runtime or the headset cannot track hands.
hands: ?HandTrackingFunctions,
refresh_rates: ?RefreshRateFunctions,
/// Null when the runtime cannot say what lenses hide.
visibility_mask: c.PFN_xrGetVisibilityMaskKHR = null,
extras: Extras,
/// How pictures go over the real world; opaque on a headset without a view of it.
blend_mode: c.XrEnvironmentBlendMode,

/// Finds the headset. `app_name` is what the runtime shows for the game;
/// `gpa` is used only during the call.
pub fn init(gpa: std.mem.Allocator, app_name: []const u8) Error!Headset {
    const extras = try findExtras(gpa);
    const instance = try createInstance(app_name, extras);
    errdefer _ = c.xrDestroyInstance(instance);
    logRuntime(instance);

    var system: c.XrSystemId = c.XR_NULL_SYSTEM_ID;
    const found = c.xrGetSystem(instance, &c.XrSystemGetInfo{ .type = c.XR_TYPE_SYSTEM_GET_INFO, .formFactor = c.XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY }, &system);
    if (found == c.XR_ERROR_FORM_FACTOR_UNAVAILABLE or found == c.XR_ERROR_FORM_FACTOR_UNSUPPORTED) {
        log.warn(.vr, "no headset is connected; connect it and start the game again", .{});
        return error.NoHeadset;
    }
    try xr.check(instance, "finding the headset", found);

    var headset: Headset = .{
        .instance = instance,
        .system = system,
        .vulkan = .{
            .requirements = try xr.function(c.PFN_xrGetVulkanGraphicsRequirements2KHR, instance, "xrGetVulkanGraphicsRequirements2KHR"),
            .create_instance = try xr.function(c.PFN_xrCreateVulkanInstanceKHR, instance, "xrCreateVulkanInstanceKHR"),
            .gpu = try xr.function(c.PFN_xrGetVulkanGraphicsDevice2KHR, instance, "xrGetVulkanGraphicsDevice2KHR"),
            .create_device = try xr.function(c.PFN_xrCreateVulkanDeviceKHR, instance, "xrCreateVulkanDeviceKHR"),
        },
        .hands = null,
        .refresh_rates = null,
        .extras = extras,
        .blend_mode = try firstBlendMode(instance, system),
    };
    if (extras.hand_tracking and headset.tracksHands()) headset.hands = .{
        .create = try xr.function(c.PFN_xrCreateHandTrackerEXT, instance, "xrCreateHandTrackerEXT"),
        .destroy = try xr.function(c.PFN_xrDestroyHandTrackerEXT, instance, "xrDestroyHandTrackerEXT"),
        .locate = try xr.function(c.PFN_xrLocateHandJointsEXT, instance, "xrLocateHandJointsEXT"),
    };
    if (extras.refresh_rate) headset.refresh_rates = .{
        .list = try xr.function(c.PFN_xrEnumerateDisplayRefreshRatesFB, instance, "xrEnumerateDisplayRefreshRatesFB"),
        .request = try xr.function(c.PFN_xrRequestDisplayRefreshRateFB, instance, "xrRequestDisplayRefreshRateFB"),
    };
    if (extras.visibility_mask) headset.visibility_mask = try xr.function(c.PFN_xrGetVisibilityMaskKHR, instance, "xrGetVisibilityMaskKHR");
    return headset;
}

/// Lets go of the headset.
pub fn deinit(headset: *Headset) void {
    _ = c.xrDestroyInstance(headset.instance);
}

/// `vkCreateInstance` as the runtime wants it: `create_info` points at a
/// `VkInstanceCreateInfo`, to which it adds what it needs. The `VkResult`, with
/// the handle in `instance` when it is 0; -3 (`VK_ERROR_INITIALIZATION_FAILED`)
/// when the runtime refused, which is logged.
pub fn createVulkanInstance(headset: *Headset, get_instance_proc_addr: *const anyopaque, create_info: *const anyopaque, instance: *usize) i32 {
    // Asking is a must before a session, and drivers old enough to fail it fail the renderer's own checks first.
    var requirements: c.XrGraphicsRequirementsVulkan2KHR = .{ .type = c.XR_TYPE_GRAPHICS_REQUIREMENTS_VULKAN2_KHR };
    xr.check(headset.instance, "asking what Vulkan the headset needs", headset.vulkan.requirements.?(headset.instance, headset.system, &requirements)) catch return vk_initialization_failed;
    headset.get_instance_proc_addr = @ptrCast(get_instance_proc_addr);
    var handle: c.VkInstance = null;
    var result: c.VkResult = vk_initialization_failed;
    xr.check(headset.instance, "creating a Vulkan instance for the headset", headset.vulkan.create_instance.?(headset.instance, &c.XrVulkanInstanceCreateInfoKHR{
        .type = c.XR_TYPE_VULKAN_INSTANCE_CREATE_INFO_KHR,
        .systemId = headset.system,
        .pfnGetInstanceProcAddr = headset.get_instance_proc_addr,
        .vulkanCreateInfo = @ptrCast(@alignCast(create_info)),
    }, &handle, &result)) catch return vk_initialization_failed;
    instance.* = @intFromPtr(handle);
    return result;
}

/// The `VkPhysicalDevice` the headset is driven by, the only one it can show pictures from.
pub fn vulkanGpu(headset: *Headset, instance: usize) xr.Error!usize {
    var gpu: c.VkPhysicalDevice = null;
    try xr.check(headset.instance, "finding the headset's GPU", headset.vulkan.gpu.?(headset.instance, &c.XrVulkanGraphicsDeviceGetInfoKHR{
        .type = c.XR_TYPE_VULKAN_GRAPHICS_DEVICE_GET_INFO_KHR,
        .systemId = headset.system,
        .vulkanInstance = @ptrFromInt(instance),
    }, &gpu));
    return @intFromPtr(gpu);
}

/// `vkCreateDevice` on `gpu` of the instance created, as `createVulkanInstance`: `create_info` points at a `VkDeviceCreateInfo`.
pub fn createVulkanDevice(headset: *Headset, gpu: usize, create_info: *const anyopaque, device: *usize) i32 {
    var handle: c.VkDevice = null;
    var result: c.VkResult = vk_initialization_failed;
    xr.check(headset.instance, "creating a Vulkan device for the headset", headset.vulkan.create_device.?(headset.instance, &c.XrVulkanDeviceCreateInfoKHR{
        .type = c.XR_TYPE_VULKAN_DEVICE_CREATE_INFO_KHR,
        .systemId = headset.system,
        .pfnGetInstanceProcAddr = headset.get_instance_proc_addr,
        .vulkanPhysicalDevice = @ptrFromInt(gpu),
        .vulkanCreateInfo = @ptrCast(@alignCast(create_info)),
    }, &handle, &result)) catch return vk_initialization_failed;
    device.* = @intFromPtr(handle);
    return result;
}

const vk_initialization_failed = -3;

/// Turns on what is there of `Extras`, and refuses a runtime without Vulkan.
fn findExtras(gpa: std.mem.Allocator) Error!Extras {
    var count: u32 = 0;
    // The first call into OpenXR, so this is where a missing runtime shows.
    const result = c.xrEnumerateInstanceExtensionProperties(null, 0, &count, null);
    if (!xr.succeeded(result)) {
        log.warn(.vr, "no OpenXR runtime answers (result {d}); start one, such as WiVRn, and start the game again", .{result});
        return error.NoRuntime;
    }
    const found = try gpa.alloc(c.XrExtensionProperties, count);
    defer gpa.free(found);
    @memset(found, .{ .type = c.XR_TYPE_EXTENSION_PROPERTIES });
    try xr.check(null, "listing OpenXR's extensions", c.xrEnumerateInstanceExtensionProperties(null, count, &count, found.ptr));
    const names = found[0..count];
    if (!has(names, c.XR_KHR_VULKAN_ENABLE2_EXTENSION_NAME)) {
        log.warn(.vr, "the OpenXR runtime does not take Vulkan (no {s})", .{c.XR_KHR_VULKAN_ENABLE2_EXTENSION_NAME});
        return error.Unsupported;
    }
    return .{
        .hand_tracking = has(names, c.XR_EXT_HAND_TRACKING_EXTENSION_NAME),
        .refresh_rate = has(names, c.XR_FB_DISPLAY_REFRESH_RATE_EXTENSION_NAME),
        .local_floor = has(names, c.XR_EXT_LOCAL_FLOOR_EXTENSION_NAME),
        .visibility_mask = has(names, c.XR_KHR_VISIBILITY_MASK_EXTENSION_NAME),
    };
}

fn has(extensions: []const c.XrExtensionProperties, name: []const u8) bool {
    for (extensions) |*extension| if (std.mem.eql(u8, std.mem.sliceTo(&extension.extensionName, 0), name)) return true;
    return false;
}

fn createInstance(app_name: []const u8, extras: Extras) Error!c.XrInstance {
    var names: [5][*:0]const u8 = undefined;
    var count: usize = 0;
    for ([_]struct { bool, [*:0]const u8 }{
        .{ true, c.XR_KHR_VULKAN_ENABLE2_EXTENSION_NAME },
        .{ extras.hand_tracking, c.XR_EXT_HAND_TRACKING_EXTENSION_NAME },
        .{ extras.refresh_rate, c.XR_FB_DISPLAY_REFRESH_RATE_EXTENSION_NAME },
        .{ extras.local_floor, c.XR_EXT_LOCAL_FLOOR_EXTENSION_NAME },
        .{ extras.visibility_mask, c.XR_KHR_VISIBILITY_MASK_EXTENSION_NAME },
    }) |extension| if (extension[0]) {
        names[count] = extension[1];
        count += 1;
    };
    var info: c.XrInstanceCreateInfo = .{
        .type = c.XR_TYPE_INSTANCE_CREATE_INFO,
        .applicationInfo = .{},
        .enabledExtensionCount = @intCast(count),
        .enabledExtensionNames = @ptrCast(&names),
    };
    xr.setName(&info.applicationInfo.applicationName, app_name);
    xr.setName(&info.applicationInfo.engineName, "ousia");

    var instance: c.XrInstance = null;
    var result: c.XrResult = 0;
    for ([_]u32{ 1, 0 }) |minor| {
        info.applicationInfo.apiVersion = apiVersion(1, minor);
        result = c.xrCreateInstance(&info, &instance);
        if (result != c.XR_ERROR_API_VERSION_UNSUPPORTED) break;
    }
    if (result == c.XR_ERROR_RUNTIME_UNAVAILABLE or result == c.XR_ERROR_RUNTIME_FAILURE) {
        log.warn(.vr, "the OpenXR runtime is installed but not running (result {d}); start it and start the game again", .{result});
        return error.NoRuntime;
    }
    try xr.check(null, "xrCreateInstance", result);
    return instance;
}

/// `XR_MAKE_VERSION`, without a patch, which changes nothing here.
fn apiVersion(major: u64, minor: u64) u64 {
    return major << 48 | minor << 32;
}

fn logRuntime(instance: c.XrInstance) void {
    var properties: c.XrInstanceProperties = .{ .type = c.XR_TYPE_INSTANCE_PROPERTIES };
    if (!xr.succeeded(c.xrGetInstanceProperties(instance, &properties))) return;
    const version = properties.runtimeVersion;
    log.info(.vr, "OpenXR runtime: {s} {d}.{d}.{d}", .{
        std.mem.sliceTo(&properties.runtimeName, 0),
        version >> 48,
        version >> 32 & 0xffff,
        version & 0xffff_ffff,
    });
}

fn firstBlendMode(instance: c.XrInstance, system: c.XrSystemId) xr.Error!c.XrEnvironmentBlendMode {
    // The runtime lists the one it likes best first; a call with room for only that one fails when there are more.
    var modes: [8]c.XrEnvironmentBlendMode = undefined;
    var count: u32 = 0;
    try xr.check(instance, "listing how the headset blends", c.xrEnumerateEnvironmentBlendModes(instance, system, c.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO, modes.len, &count, &modes));
    // A game fills the view, so see-through headsets are asked for a dark world if they have one.
    for (modes[0..count]) |mode| if (mode == c.XR_ENVIRONMENT_BLEND_MODE_OPAQUE) return mode;
    return modes[0];
}

/// Whether this headset can track hands, and says what it is called in the log.
fn tracksHands(headset: *Headset) bool {
    var hand_tracking: c.XrSystemHandTrackingPropertiesEXT = .{ .type = c.XR_TYPE_SYSTEM_HAND_TRACKING_PROPERTIES_EXT };
    var properties: c.XrSystemProperties = .{ .type = c.XR_TYPE_SYSTEM_PROPERTIES, .next = &hand_tracking };
    if (!xr.succeeded(c.xrGetSystemProperties(headset.instance, headset.system, &properties))) return false;
    const tracked = hand_tracking.supportsHandTracking == c.XR_TRUE;
    log.info(.vr, "headset: {s}, hand tracking {s}", .{ std.mem.sliceTo(&properties.systemName, 0), if (tracked) "supported" else "not supported" });
    return tracked;
}

test "OpenXR versions are packed as its headers do" {
    try std.testing.expectEqual(@as(u64, 0x0001_0001_0000_0000), apiVersion(1, 1));
}
