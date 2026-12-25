//! The game window: owns SDL video for its lifetime, switches window
//! modes, and tracks close, resize, and display-scale changes. Main thread only; at most one
//! `Window` may exist, since it initialises and shuts down SDL itself.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const sdl = @import("sdl.zig");
const input = @import("input.zig");
const InputEvent = @import("InputEvent.zig");

const log = core.log;

/// The one game window; create with `init`, release with `deinit`.
pub const Window = @This();

/// Startup failures; the SDL reason is logged before returning.
pub const Error = error{ VideoInitFailed, WindowCreateFailed, SurfaceCreateFailed };

/// A size in logical units (`Window.size`) or physical pixels
/// (`Window.pixel_size`).
pub const Size = struct {
    width: u32,
    height: u32,
};

/// How the window covers the screen. Every mode keeps the display's own
/// resolution; rendering at another resolution is the renderer's job.
pub const Mode = enum(u8) {
    windowed,
    /// A borderless window covering its display.
    borderless,
    /// Fullscreen with the display to itself, where the OS supports it.
    exclusive,
};

/// Creation settings; sizes are logical units, scaled by the compositor.
pub const Config = struct {
    /// The game's name, also reported to the GPU driver; must outlive the window.
    title: [:0]const u8,
    /// Applied before the first frame, so a fullscreen window never shows windowed first.
    mode: Mode = .windowed,
    /// Size when windowed.
    width: u32 = 1280,
    height: u32 = 720,
};

handle: *sdl.Window,
/// `Config.title`.
title: [:0]const u8,
/// Logical size; mouse coordinates and UI layout use this.
size: Size,
/// Drawable size in physical pixels; the swapchain uses this.
pixel_size: Size,
/// Content scale the user expects (1.0 = 100%, 2.0 = 200%).
display_scale: f32,
/// Set once the user or the OS asks the window to close.
close_requested: bool = false,
/// Whether the cursor is hidden and motion reported raw (`setRelativeMouse`).
relative_mouse: bool = false,
/// The mode last asked for with `setMode`, even where it fell back to borderless.
mode: Mode = .windowed,
/// Logical size the window takes whenever it is windowed.
windowed_size: Size,
/// False where the windowing system has no exclusive fullscreen (Wayland).
exclusive_supported: bool,
/// Set once the fallback from exclusive to borderless has been logged.
exclusive_fallback_logged: bool = false,

/// Initialises SDL video and opens a resizable, high-DPI Vulkan window.
/// Wayland shows it on the first presented frame, so present one early.
pub fn init(config: Config) Error!Window {
    // Normal priority, so a user's SDL_VIDEO_DRIVER environment variable still wins;
    // SDL reports that override as a failure, which is expected and ignored.
    if (builtin.os.tag == .linux) sdl.setHint("SDL_VIDEO_DRIVER", "wayland,x11") catch {};
    sdl.init(.{ .video = true, .events = true }) catch {
        log.err(.platform, "SDL video init failed: {s}", .{sdlError()});
        return error.VideoInitFailed;
    };
    errdefer sdl.quit();

    const handle = sdl.createWindow(config.title, @intCast(config.width), @intCast(config.height), .{
        .resizable = true,
        .high_pixel_density = true,
        .vulkan = true,
    }) catch {
        log.err(.platform, "window creation failed: {s}", .{sdlError()});
        return error.WindowCreateFailed;
    };

    var window = Window{
        .handle = handle,
        .title = config.title,
        .size = .{ .width = config.width, .height = config.height },
        .pixel_size = .{ .width = config.width, .height = config.height },
        .display_scale = 1.0,
        .windowed_size = .{ .width = config.width, .height = config.height },
        .exclusive_supported = !isWayland(),
    };
    if (config.mode != .windowed) window.setMode(config.mode, window.windowed_size);
    window.refreshSize();
    window.refreshPixelSize();
    window.refreshDisplayScale();
    logDriver();
    log.info(.platform, "window {d}x{d} ({d}x{d} px, scale {d:.2})", .{
        window.size.width,       window.size.height,
        window.pixel_size.width, window.pixel_size.height,
        window.display_scale,
    });
    return window;
}

/// Destroys the window and shuts SDL down.
pub fn deinit(window: *Window) void {
    sdl.destroyWindow(window.handle);
    sdl.quit();
}

/// Lets Ctrl+C in a terminal end the program at once, where until now it asked
/// the window to close. Call when no more events will be polled, so a slow or
/// stuck shutdown can still be stopped.
pub fn stopCatchingInterrupts(_: *Window) void {
    if (builtin.os.tag != .linux) return;
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &default, null);
    std.posix.sigaction(.TERM, &default, null);
}

/// Handles every queued event without blocking, appending input events
/// to `out` in arrival order; `gpa` only grows `out`, so none is dropped.
pub fn pollEvents(window: *Window, out: *std.ArrayList(InputEvent), gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
    var event: sdl.Event = undefined;
    while (sdl.pollEvent(&event)) {
        window.handleEvent(&event);
        try input.translate(&event, out, gpa);
    }
}

/// Hides and confines the cursor and reports raw motion (for mouselook),
/// or restores the normal cursor. Failure is logged and leaves it as is.
pub fn setRelativeMouse(window: *Window, enabled: bool) void {
    sdl.setWindowRelativeMouseMode(window.handle, enabled) catch {
        log.warn(.platform, "relative mouse mode change failed: {s}", .{sdlError()});
        return;
    };
    window.relative_mouse = enabled;
}

/// Starts or stops text events (`InputEvent.Kind.text`); off by default,
/// since it can open an on-screen keyboard or IME. Failure is logged.
pub fn setTextInput(window: *Window, enabled: bool) void {
    const result = if (enabled) sdl.startTextInput(window.handle) else sdl.stopTextInput(window.handle);
    result catch log.warn(.platform, "text input change failed: {s}", .{sdlError()});
}

/// Switches to `mode`; `windowed_size` (logical units) is used whenever the
/// window is windowed. Changes may finish asynchronously and arrive as resize
/// events, so the swapchain follows on its own. Failures are logged.
pub fn setMode(window: *Window, mode: Mode, windowed_size: Size) void {
    window.mode = mode;
    window.windowed_size = windowed_size;
    const result = switch (mode) {
        .windowed => window.enterWindowed(windowed_size),
        .borderless => window.enterFullscreen(null),
        .exclusive => window.enterExclusive(),
    };
    result catch {
        log.warn(.platform, "switching to {t} failed: {s}", .{ mode, sdlError() });
        return;
    };
    log.info(.platform, "window mode {t}", .{mode});
}

fn enterWindowed(window: *Window, size: Size) sdl.Error!void {
    try sdl.setWindowFullscreen(window.handle, false);
    try sdl.setWindowSize(window.handle, @intCast(size.width), @intCast(size.height));
}

/// Fullscreen at `display_mode`, or borderless when it is null.
fn enterFullscreen(window: *Window, display_mode: ?*const sdl.DisplayMode) sdl.Error!void {
    try sdl.setWindowFullscreenMode(window.handle, display_mode);
    try sdl.setWindowFullscreen(window.handle, true);
}

/// Exclusive at the desktop's current mode, so the monitor never switches
/// resolution; borderless where exclusive is unsupported.
fn enterExclusive(window: *Window) sdl.Error!void {
    if (!window.exclusive_supported) {
        if (!window.exclusive_fallback_logged) {
            log.info(.platform, "no exclusive fullscreen on this windowing system, using borderless", .{});
            window.exclusive_fallback_logged = true;
        }
        return window.enterFullscreen(null);
    }
    const display = try sdl.getDisplayForWindow(window.handle);
    try window.enterFullscreen(try sdl.getDesktopDisplayMode(display));
}

/// The size of the desktop on the window's display, in logical units (as
/// `windowed_size`), for offering window sizes that fit; null (logged) when
/// SDL cannot tell.
pub fn desktopSize(window: *const Window) ?Size {
    const display = sdl.getDisplayForWindow(window.handle) catch return desktopUnknown();
    const mode = sdl.getDesktopDisplayMode(display) catch return desktopUnknown();
    return .{ .width = @intCast(mode.w), .height = @intCast(mode.h) };
}

fn desktopUnknown() ?Size {
    log.warn(.platform, "querying the desktop size failed: {s}", .{sdlError()});
    return null;
}

/// Creates a Vulkan surface for this window. `instance` is the raw
/// `VkInstance`, created with `VulkanLibrary.instanceExtensions`; returns
/// the raw `VkSurfaceKHR`, destroyed with `destroyVulkanSurface`.
pub fn createVulkanSurface(window: *Window, instance: usize) Error!u64 {
    const surface = sdl.vk.createSurface(window.handle, @fromBackingInt(@intCast(instance)), null) catch {
        log.err(.platform, "Vulkan surface creation failed: {s}", .{sdlError()});
        return error.SurfaceCreateFailed;
    };
    return @backingInt(surface);
}

/// Destroys a surface from `createVulkanSurface`; call before `deinit`.
pub fn destroyVulkanSurface(_: *Window, instance: usize, surface: u64) void {
    sdl.vk.destroySurface(@fromBackingInt(@intCast(instance)), @fromBackingInt(@intCast(surface)), null);
}

fn handleEvent(window: *Window, event: *const sdl.Event) void {
    switch (event.type) {
        .quit, .window_close_requested => window.close_requested = true,
        .window_resized => {
            window.refreshSize();
            log.debug(.platform, "window resized to {d}x{d}", .{ window.size.width, window.size.height });
        },
        .window_pixel_size_changed => {
            window.refreshPixelSize();
            log.debug(.platform, "drawable resized to {d}x{d} px", .{ window.pixel_size.width, window.pixel_size.height });
        },
        .window_enter_fullscreen => log.debug(.platform, "entered fullscreen", .{}),
        .window_leave_fullscreen => log.debug(.platform, "left fullscreen", .{}),
        .window_display_scale_changed => {
            window.refreshDisplayScale();
            log.info(.platform, "display scale changed to {d:.2}", .{window.display_scale});
        },
        else => {},
    }
}

fn refreshSize(window: *Window) void {
    var w: c_int = 0;
    var h: c_int = 0;
    sdl.getWindowSize(window.handle, &w, &h) catch {
        log.warn(.platform, "querying window size failed: {s}", .{sdlError()});
        return;
    };
    window.size = .{ .width = @intCast(w), .height = @intCast(h) };
}

fn refreshPixelSize(window: *Window) void {
    var w: c_int = 0;
    var h: c_int = 0;
    sdl.getWindowSizeInPixels(window.handle, &w, &h) catch {
        log.warn(.platform, "querying drawable size failed: {s}", .{sdlError()});
        return;
    };
    window.pixel_size = .{ .width = @intCast(w), .height = @intCast(h) };
}

fn refreshDisplayScale(window: *Window) void {
    window.display_scale = sdl.getWindowDisplayScale(window.handle) orelse {
        log.warn(.platform, "querying display scale failed: {s}", .{sdlError()});
        return;
    };
}

fn logDriver() void {
    const driver: []const u8 = sdl.getCurrentVideoDriver() orelse "unknown";
    log.info(.platform, "video driver: {s}", .{driver});
    if (builtin.os.tag == .linux and !isWayland()) {
        log.warn(.platform, "not running on native Wayland (driver {s})", .{driver});
    }
}

fn isWayland() bool {
    const driver = sdl.getCurrentVideoDriver() orelse return false;
    return std.mem.eql(u8, driver, "wayland");
}

fn sdlError() []const u8 {
    return sdl.getError();
}
