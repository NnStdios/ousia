//! Plays sound through SDL, which reaches the system's own audio server: on
//! Linux a PipeWire stream, with none of PulseAudio's buffering in between.

const std = @import("std");
const core = @import("core");
const sdl = @import("sdl.zig");

/// Must not move between `open` and `close`.
const AudioOutput = @This();

pub const Error = error{AudioOutputFailed};

/// Fills interleaved `samples`, on SDL's audio thread.
pub const Render = *const fn (ctx: *anyopaque, samples: []f32) void;

pub const Format = struct {
    channels: u32,
    /// Hz.
    sample_rate: u32,
    /// Frames the system should ask for at a time; it may choose otherwise.
    period_frames: u32,
};

const block_samples_max = 8192;

render: Render = undefined,
render_ctx: *anyopaque = undefined,
stream: ?*sdl.AudioStream = null,
/// Whether the audio thread has asked to run in real time yet.
thread_prepared: bool = false,

/// Starts asking `render` for sound. Slow: opens the device. The reason for a
/// failure is logged.
pub fn open(output: *AudioOutput, format: Format, render: Render, render_ctx: *anyopaque) Error!void {
    output.thread_prepared = false;
    output.render = render;
    output.render_ctx = render_ctx;
    var period_text: [16]u8 = undefined;
    const period = std.fmt.bufPrintSentinel(&period_text, "{d}", .{format.period_frames}, 0) catch unreachable; // a u32 fits
    sdl.setHint(sdl.hint_audio_device_sample_frames, period) catch {};
    sdl.setHint(sdl.hint_audio_device_stream_role, "Game") catch {};
    sdl.setHint(sdl.hint_thread_force_realtime_time_critical, "1") catch {};
    sdl.initSubSystem(.{ .audio = true }) catch return failed();
    const spec: sdl.AudioSpec = .{ .format = .f32, .channels = @intCast(format.channels), .freq = @intCast(format.sample_rate) };
    const stream = sdl.openAudioDeviceStream(sdl.audio_device_default_playback, &spec, onMoreNeeded, output) catch return failed();
    errdefer sdl.destroyAudioStream(stream);
    sdl.resumeAudioStreamDevice(stream) catch return failed();
    output.stream = stream;
}

fn failed() Error {
    core.log.warn(.platform, "SDL audio failed: {s}", .{sdl.getError()});
    return error.AudioOutputFailed;
}

/// Stops the sound; `render` is never called after this returns.
pub fn close(output: *AudioOutput) void {
    if (output.stream) |stream| sdl.destroyAudioStream(stream);
    output.stream = null;
}

/// At normal priority the system pauses this thread for milliseconds at a
/// time, which is a dropout whatever the block size.
fn prepareThread(output: *AudioOutput) void {
    output.thread_prepared = true;
    sdl.setCurrentThreadPriority(.time_critical) catch core.log.warn(.platform, "audio thread stays at normal priority: {s}", .{sdl.getError()});
}

fn onMoreNeeded(ctx: ?*anyopaque, stream: *sdl.AudioStream, additional_bytes: c_int, _: c_int) callconv(.c) void {
    const output: *AudioOutput = @ptrCast(@alignCast(ctx.?)); // `open` always passes it
    if (!output.thread_prepared) output.prepareThread();
    var block: [block_samples_max]f32 = undefined;
    var samples_left: usize = @intCast(@divTrunc(additional_bytes, @sizeOf(f32)));
    while (samples_left > 0) {
        const count = @min(samples_left, block.len);
        output.render(output.render_ctx, block[0..count]);
        sdl.putAudioStreamData(f32, stream, block[0..count]) catch return;
        samples_left -= count;
    }
}
