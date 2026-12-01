//! The Vulkan instance: requires Vulkan 1.3, enables the windowing system's
//! extensions, and in debug builds the Khronos validation layer (with sync
//! validation) reporting through the engine log.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const platform = @import("platform");
const vk = @import("vulkan");

const log = core.log;

/// Owns the `VkInstance` and, with validation, its debug messenger; free
/// with `deinit` after every object created from it. Must not move once a
/// proxy from `api` is in use. Main thread only.
pub const Instance = @This();

/// Startup failures; the reason is logged before returning.
pub const Error = error{ VulkanTooOld, InstanceCreateFailed } ||
    platform.VulkanLibrary.Error ||
    std.mem.Allocator.Error;

/// The lowest instance and device version the renderer runs on.
pub const required_version = vk.API_VERSION_1_3;

/// Validation is a debug aid; release builds never pay for it.
const want_validation = builtin.mode == .debug;
const validation_layer = "VK_LAYER_KHRONOS_validation";

wrapper: vk.InstanceWrapper,
handle: vk.Instance,
/// Null when validation is off or its layer is not installed.
messenger: ?vk.DebugUtilsMessengerEXT,

/// Creates the instance. Drivers see `app_name`, and some tune for it.
/// `gpa` is used only for temporary queries.
pub fn init(gpa: std.mem.Allocator, library: *const platform.VulkanLibrary, app_name: [:0]const u8) Error!Instance {
    const get_proc_addr: vk.PfnGetInstanceProcAddr = @ptrCast(library.get_instance_proc_addr);
    const base = vk.BaseWrapper.load(get_proc_addr);
    try requireVersion(base);

    var extensions: std.ArrayList([*:0]const u8) = .empty;
    defer extensions.deinit(gpa);
    try extensions.appendSlice(gpa, try library.instanceExtensions());

    const validation = if (want_validation) try findValidation(gpa, base) else Validation{};
    var layers: std.ArrayList([*:0]const u8) = .empty;
    defer layers.deinit(gpa);
    if (validation.layer) {
        try layers.append(gpa, validation_layer);
        try extensions.append(gpa, vk.instance_extensions.ext_debug_utils.name);
        if (validation.layer_settings) try extensions.append(gpa, vk.instance_extensions.ext_layer_settings.name);
    }

    const sync_validation: vk.Bool32 = .true;
    const settings = [_]vk.LayerSettingEXT{.{
        .p_layer_name = validation_layer,
        .p_setting_name = "validate_sync",
        .type = .bool32_ext,
        .value_count = 1,
        .p_values = &sync_validation,
    }};
    const settings_info: vk.LayerSettingsCreateInfoEXT = .{ .setting_count = settings.len, .p_settings = &settings };
    // Chained so messages from vkCreateInstance and vkDestroyInstance are reported too.
    var messenger_info = messengerCreateInfo();
    if (validation.layer_settings) messenger_info.p_next = &settings_info;

    const app_info: vk.ApplicationInfo = .{
        .p_application_name = app_name,
        .application_version = 0,
        .p_engine_name = "ousia",
        .engine_version = 0,
        .api_version = required_version.toU32(),
    };
    const handle = base.createInstance(&.{
        .p_next = if (validation.layer) &messenger_info else null,
        .p_application_info = &app_info,
        .enabled_layer_count = @intCast(layers.items.len),
        .pp_enabled_layer_names = layers.items.ptr,
        .enabled_extension_count = @intCast(extensions.items.len),
        .pp_enabled_extension_names = extensions.items.ptr,
    }, null) catch |err| {
        log.err(.render, "vkCreateInstance failed: {t}", .{err});
        return error.InstanceCreateFailed;
    };

    var instance: Instance = .{
        .wrapper = vk.InstanceWrapper.load(handle, base.dispatch.vkGetInstanceProcAddr.?),
        .handle = handle,
        .messenger = null,
    };
    errdefer instance.api().destroyInstance(null);
    if (validation.layer) {
        instance.messenger = instance.api().createDebugUtilsMessengerEXT(&messengerCreateInfo(), null) catch |err| {
            log.err(.render, "creating the debug messenger failed: {t}", .{err});
            return error.InstanceCreateFailed;
        };
    }
    log.info(.render, "Vulkan instance created (validation {s})", .{
        if (!validation.layer) "off" else if (validation.layer_settings) "on, with sync" else "on, without sync",
    });
    return instance;
}

/// Destroys the debug messenger and the instance.
pub fn deinit(instance: *Instance) void {
    const vki = instance.api();
    if (instance.messenger) |messenger| vki.destroyDebugUtilsMessengerEXT(messenger, null);
    vki.destroyInstance(null);
}

/// Instance-level Vulkan calls bound to this instance.
pub fn api(instance: *const Instance) vk.InstanceProxy {
    return .init(instance.handle, &instance.wrapper);
}

fn requireVersion(base: vk.BaseWrapper) Error!void {
    // vkEnumerateInstanceVersion is missing exactly on Vulkan 1.0 loaders.
    const raw = if (base.dispatch.vkEnumerateInstanceVersion == null) vk.API_VERSION_1_0.toU32() else base.enumerateInstanceVersion() catch |err| {
        log.err(.render, "querying the Vulkan version failed: {t}", .{err});
        return error.VulkanTooOld;
    };
    if (raw < required_version.toU32()) {
        const version: vk.Version = @bitCast(raw);
        log.err(.render, "Vulkan {d}.{d} found; Vulkan 1.3 or newer is needed (update the GPU driver)", .{ version.major, version.minor });
        return error.VulkanTooOld;
    }
}

const Validation = struct {
    layer: bool = false,
    layer_settings: bool = false,
};

fn findValidation(gpa: std.mem.Allocator, base: vk.BaseWrapper) Error!Validation {
    const layers = base.enumerateInstanceLayerPropertiesAlloc(gpa) catch |err| return queryFailed(err);
    defer gpa.free(layers);
    for (layers) |layer| {
        if (std.mem.eql(u8, cName(&layer.layer_name), validation_layer)) break;
    } else {
        log.warn(.render, "{s} is not installed; running without validation", .{validation_layer});
        return .{};
    }

    const extensions = base.enumerateInstanceExtensionPropertiesAlloc(validation_layer, gpa) catch |err| return queryFailed(err);
    defer gpa.free(extensions);
    for (extensions) |extension| {
        if (std.mem.eql(u8, cName(&extension.extension_name), vk.instance_extensions.ext_layer_settings.name)) {
            return .{ .layer = true, .layer_settings = true };
        }
    }
    log.warn(.render, "the validation layer is too old for {s}; running without sync validation", .{vk.instance_extensions.ext_layer_settings.name});
    return .{ .layer = true };
}

fn queryFailed(err: anyerror) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    log.err(.render, "querying Vulkan layers failed: {t}", .{err});
    return error.InstanceCreateFailed;
}

fn messengerCreateInfo() vk.DebugUtilsMessengerCreateInfoEXT {
    return .{
        .message_severity = .{ .warning_ext = true, .error_ext = true },
        .message_type = .{ .general_ext = true, .validation_ext = true, .performance_ext = true },
        .pfn_user_callback = onDebugMessage,
    };
}

/// May run on any thread the driver uses; the logger serialises writes.
fn onDebugMessage(
    severity: vk.DebugUtilsMessageSeverityFlagsEXT,
    _: vk.DebugUtilsMessageTypeFlagsEXT,
    data: ?*const vk.DebugUtilsMessengerCallbackDataEXT,
    _: ?*anyopaque,
) callconv(vk.vulkan_call_conv) vk.Bool32 {
    const message: []const u8 = if (data) |d| if (d.p_message) |m| std.mem.span(m) else "(no message)" else "(no data)";
    if (data) |d| {
        // Not an error: a game's own quad shader reads what it needs of the vertex stage all quads share.
        if (d.p_message_id_name) |id| if (std.mem.eql(u8, std.mem.span(id), "WARNING-Shader-OutputNotConsumed")) return .false;
    }
    if (severity.error_ext) log.err(.render, "vulkan: {s}", .{message}) else log.warn(.render, "vulkan: {s}", .{message});
    return .false;
}

/// The text of a fixed-size, NUL-padded name field from a Vulkan struct.
pub fn cName(field: []const u8) []const u8 {
    return std.mem.sliceTo(field, 0);
}
