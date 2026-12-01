//! A monotonic nanosecond clock for the client loop (SDL's high-resolution
//! timer). Never read inside `sim`; the simulation only sees tick numbers.

const sdl = @import("sdl.zig");

/// Measures time between `lap` calls; any thread, one owner per instance.
pub const Clock = @This();

last_ns: u64,

/// Starts timing from now. SDL must be initialised (create the `Window`
/// first).
pub fn init() Clock {
    return .{ .last_ns = sdl.getTicksNS() };
}

/// Nanoseconds since the previous `lap` (or `init`), restarting the lap.
pub fn lap(clock: *Clock) u64 {
    const now = sdl.getTicksNS();
    const elapsed = now - clock.last_ns;
    clock.last_ns = now;
    return elapsed;
}

/// Blocks for `ns` nanoseconds as exactly as the OS allows; spins for the
/// final stretch, so keep waits short (one tick or less).
pub fn sleep(ns: u64) void {
    sdl.delayPrecise(ns);
}
