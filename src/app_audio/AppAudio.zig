//! Wires `audio` to an app: its cvars and commands in the console, and the
//! platform's low-latency output.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const platform = @import("platform");
const audio_layer = @import("audio");
const App = @import("app").App;

const Audio = audio_layer.Audio;

/// Must not move after `init`.
pub const AppAudio = @This();

pub const Config = struct {
    /// Places sounds in the world, such as `steam_audio`'s; null pans them.
    spatializer: ?audio_layer.Spatializer.Create = null,
};

audio: Audio,
output: platform.AudioOutput,

/// Registers the sound cvars and commands. Call between `App.init` and
/// `App.start`; silent until `start`.
pub fn init(sound: *AppAudio, app: *App, config: Config) (core.CvarRegistry.Error || core.CommandRegistry.Error)!void {
    sound.output = .{};
    sound.audio = .init(app.gpa, app.io, &app.folders.vfs);
    if (config.spatializer) |create| sound.audio.useSpatializer(create);
    // Windows stays on miniaudio, whose WASAPI path can already ask for short periods.
    if (builtin.os.tag == .linux) sound.audio.useNativeOutput(nativeOutput(&sound.output));
    try Audio.registerCvars(&app.cvars);
    try sound.audio.watchCvars(&app.cvars);
    try sound.audio.registerCommands(&app.commands);
}

/// Stops the sound, before anything it plays from goes away.
pub fn deinit(sound: *AppAudio) void {
    sound.audio.deinit();
}

/// Opens the device in the background; with none, the game runs silent
/// (logged). Call after `App.start`, so the saved settings count.
pub fn start(sound: *AppAudio) void {
    sound.audio.start() catch |err| core.log.warn(.audio, "no sound: cannot start the audio thread: {t}", .{err});
}

fn nativeOutput(output: *platform.AudioOutput) audio_layer.NativeOutput {
    return .{ .ctx = output, .open = openAudioOutput, .close = closeAudioOutput };
}

fn openAudioOutput(ctx: *anyopaque, format: audio_layer.NativeOutput.Format, render: audio_layer.NativeOutput.Render, render_ctx: *anyopaque) audio_layer.NativeOutput.OpenError!void {
    const output: *platform.AudioOutput = @ptrCast(@alignCast(ctx));
    try output.open(.{ .channels = format.channels, .sample_rate = format.sample_rate, .period_frames = format.period_frames }, render, render_ctx);
}

fn closeAudioOutput(ctx: *anyopaque) void {
    const output: *platform.AudioOutput = @ptrCast(@alignCast(ctx));
    output.close();
}
