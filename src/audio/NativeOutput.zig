//! Where finished sound can go instead of miniaudio's own device, for a
//! lower-latency path to the system. Plain function pointers, so `audio`
//! needs no other layer: the client wires one in.

/// Copies freely; `ctx` must outlive it.
const NativeOutput = @This();

/// Fills interleaved `samples`, on the output's own thread.
pub const Render = *const fn (ctx: *anyopaque, samples: []f32) void;

pub const Format = struct {
    channels: u32,
    /// Hz.
    sample_rate: u32,
    /// Frames the system should ask for at a time; it may choose otherwise.
    period_frames: u32,
};

pub const OpenError = error{AudioOutputFailed};

ctx: *anyopaque,
/// Starts calling `render`. Slow: opens the device.
open: *const fn (ctx: *anyopaque, format: Format, render: Render, render_ctx: *anyopaque) OpenError!void,
/// Stops; `render` is never called after this returns.
close: *const fn (ctx: *anyopaque) void,
