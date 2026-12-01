//! The Vulkan loader as SDL provides it: the entry point the renderer loads
//! every Vulkan function through, the instance extensions the windowing
//! system needs, and per-queue presentation support.

const std = @import("std");
const core = @import("core");
const sdl = @import("sdl.zig");

const log = core.log;

/// Holds one SDL reference to the loaded Vulkan library; release with
/// `deinit`. Create after the `Window` (SDL video must be running) and
/// destroy before it. Main thread only.
pub const VulkanLibrary = @This();

/// Startup failures; the SDL reason is logged before returning.
pub const Error = error{ VulkanLoadFailed, VulkanExtensionsUnavailable };

/// `vkGetInstanceProcAddr`, typeless so this layer stays free of Vulkan
/// bindings; the renderer casts it to its own function pointer type.
get_instance_proc_addr: *const anyopaque,

/// Loads the system Vulkan loader.
pub fn init() Error!VulkanLibrary {
    sdl.vk.loadLibrary(null) catch {
        log.err(.platform, "loading the Vulkan library failed: {s}", .{sdl.getError()});
        return error.VulkanLoadFailed;
    };
    errdefer sdl.vk.unloadLibrary();
    const proc_addr = sdl.vk.getVkGetInstanceProcAddr() catch {
        log.err(.platform, "vkGetInstanceProcAddr not found: {s}", .{sdl.getError()});
        return error.VulkanLoadFailed;
    };
    return .{ .get_instance_proc_addr = proc_addr };
}

/// Drops this reference to the Vulkan library; every Vulkan instance must
/// already be destroyed.
pub fn deinit(_: *VulkanLibrary) void {
    sdl.vk.unloadLibrary();
}

/// Instance extensions the windowing system needs for presenting; owned
/// by SDL and valid until `deinit`.
pub fn instanceExtensions(_: *const VulkanLibrary) Error![]const [*:0]const u8 {
    return sdl.vk.getInstanceExtensions() catch {
        log.err(.platform, "querying Vulkan instance extensions failed: {s}", .{sdl.getError()});
        return error.VulkanExtensionsUnavailable;
    };
}

/// Whether `queue_family` of `physical_device` can present to this
/// platform's windows. Handles are the raw `VkInstance` and
/// `VkPhysicalDevice` values; the instance must have `instanceExtensions`
/// enabled.
pub fn presentationSupport(_: *const VulkanLibrary, instance: usize, physical_device: usize, queue_family: u32) bool {
    return sdl.vk.getPresentationSupport(@fromBackingInt(@intCast(instance)), @fromBackingInt(@intCast(physical_device)), queue_family);
}
