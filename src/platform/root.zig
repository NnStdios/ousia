//! Platform layer: windowing, input, and timing over SDL3. SDL types never
//! leave this layer.

const std = @import("std");
const sdl3 = @import("sdl3");

/// The game window (SDL video lifetime, close, resize, display scale).
pub const Window = @import("Window.zig");

/// Low-latency sound output, through the system's native audio server.
pub const AudioOutput = @import("AudioOutput.zig");

/// Monotonic nanosecond clock for the client loop.
pub const Clock = @import("Clock.zig");

/// One input event (keys, mouse, wheel, text) in engine terms.
pub const InputEvent = @import("InputEvent.zig");

/// The Vulkan loader entry point and windowing-system queries for the renderer.
pub const VulkanLibrary = @import("VulkanLibrary.zig");

/// The system clipboard's text.
pub const clipboard = @import("clipboard.zig");

/// Per-user folders the engine writes to.
pub const paths = @import("paths.zig");

test {
    _ = &Window;
    std.testing.refAllDecls(AudioOutput);
    _ = &Clock;
    _ = &InputEvent;
    _ = &VulkanLibrary;
    std.testing.refAllDecls(clipboard);
    _ = &paths;
    _ = @import("input.zig");
}

test "zig-sdl3 compiles on this Zig version" {
    // zig-sdl3 binds every SDL header, far past the default comptime branch quota.
    @setEvalBranchQuota(100_000);
    std.testing.refAllDecls(sdl3);
    // refAllDecls skips type layouts; this catches broken event bindings.
    std.mem.doNotOptimizeAway(@sizeOf(sdl3.Event));
}
