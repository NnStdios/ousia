//! The room around the listener, as one reverb every voice sends to. A bake
//! holds a room per listener position, whatever the sound, so one effect
//! serves them all and its cost does not grow with the number of voices.

const std = @import("std");
const audio = @import("audio");
const phonon = @import("phonon");
const SteamAudioProbes = @import("SteamAudioProbes.zig");
const SteamAudioScene = @import("SteamAudioScene.zig");
const SteamAudioSimulation = @import("SteamAudioSimulation.zig");

const VoiceEffect = audio.VoiceEffect;

/// Created and destroyed off the audio thread, as both allocate; `process`
/// neither allocates nor locks. Must not outlive `simulation`, and holds its
/// own reference to `hrtf`.
const SteamAudioRoom = @This();

const bands = phonon.IPL_NUM_BANDS;
const channels = 2;

pub const Error = error{SteamAudioFailed};

context: phonon.IPLContext,
hrtf: phonon.IPLHRTF,
simulation: *SteamAudioSimulation,
reflection: phonon.IPLReflectionEffect = null,
decode: phonon.IPLAmbisonicsDecodeEffect = null,
frame_size: u32,
mono: phonon.IPLAudioBuffer = .{},
wet: phonon.IPLAudioBuffer = .{},
ears: phonon.IPLAudioBuffer = .{},
/// Its tail is still sounding, so silence coming in does not mean silence going out.
ringing: bool = false,

/// Fills in `room`, which must not move until `deinit`.
pub fn init(room: *SteamAudioRoom, context: phonon.IPLContext, hrtf: phonon.IPLHRTF, audio_settings: phonon.IPLAudioSettings, simulation: *SteamAudioSimulation) Error!void {
    room.* = .{
        .context = context,
        .hrtf = phonon.iplHRTFRetain(hrtf),
        .simulation = simulation,
        .frame_size = @intCast(audio_settings.frameSize),
    };
    errdefer room.deinit();
    var settings = audio_settings;
    var reflection_settings: phonon.IPLReflectionEffectSettings = .{
        .type = phonon.IPL_REFLECTIONEFFECTTYPE_HYBRID,
        .irSize = @intFromFloat(@ceil(SteamAudioProbes.reverb_seconds * @as(f32, @floatFromInt(audio_settings.samplingRate)))),
        .numChannels = SteamAudioProbes.reverb_channels,
    };
    try check(phonon.iplReflectionEffectCreate(context, &settings, &reflection_settings, &room.reflection));
    var decode_settings: phonon.IPLAmbisonicsDecodeEffectSettings = .{
        .speakerLayout = .{ .type = phonon.IPL_SPEAKERLAYOUTTYPE_STEREO },
        .hrtf = hrtf,
        .maxOrder = SteamAudioProbes.reverb_order,
    };
    try check(phonon.iplAmbisonicsDecodeEffectCreate(context, &settings, &decode_settings, &room.decode));
    try check(phonon.iplAudioBufferAllocate(context, 1, audio_settings.frameSize, &room.mono));
    try check(phonon.iplAudioBufferAllocate(context, SteamAudioProbes.reverb_channels, audio_settings.frameSize, &room.wet));
    try check(phonon.iplAudioBufferAllocate(context, channels, audio_settings.frameSize, &room.ears));
}

pub fn deinit(room: *SteamAudioRoom) void {
    if (room.ears.data != null) phonon.iplAudioBufferFree(room.context, &room.ears);
    if (room.wet.data != null) phonon.iplAudioBufferFree(room.context, &room.wet);
    if (room.mono.data != null) phonon.iplAudioBufferFree(room.context, &room.mono);
    if (room.decode != null) phonon.iplAmbisonicsDecodeEffectRelease(&room.decode);
    if (room.reflection != null) phonon.iplReflectionEffectRelease(&room.reflection);
    phonon.iplHRTFRelease(&room.hrtf);
}

pub fn effect(room: *SteamAudioRoom) VoiceEffect {
    return .{ .ctx = room, .process = process };
}

fn process(ctx: *anyopaque, frames: []f32, _: []f32) void {
    const room: *SteamAudioRoom = @ptrCast(@alignCast(ctx));
    const reverb = &room.simulation.reverb;
    const ir = reverb.ir.load(.monotonic);
    if (frames.len != room.frame_size * channels or ir == null or !reverb.enabled.load(.monotonic)) return @memset(frames, 0);

    const mono = room.mono.data[0];
    var heard = false;
    for (0..room.frame_size) |frame| {
        mono[frame] = (frames[frame * channels] + frames[frame * channels + 1]) / 2;
        heard = heard or mono[frame] != 0;
    }
    if (!heard and !room.ringing) return @memset(frames, 0);

    var reflection_params: phonon.IPLReflectionEffectParams = .{
        .type = phonon.IPL_REFLECTIONEFFECTTYPE_HYBRID,
        .ir = ir,
        .delay = reverb.delay.load(.monotonic),
        .numChannels = reverb.channels.load(.monotonic),
        .irSize = reverb.samples.load(.monotonic),
    };
    for (&reflection_params.reverbTimes, &reverb.times) |*band, *value| band.* = value.load(.monotonic);
    for (&reflection_params.eq, &reverb.eq) |*band, *value| band.* = value.load(.monotonic);
    const state = phonon.iplReflectionEffectApply(room.reflection, &reflection_params, &room.mono, &room.wet, null);
    room.ringing = state == phonon.IPL_AUDIOEFFECTSTATE_TAILREMAINING;

    const axes = room.simulation.listenerAxes();
    var decode_params: phonon.IPLAmbisonicsDecodeEffectParams = .{
        .order = SteamAudioProbes.reverb_order,
        .hrtf = room.hrtf,
        .orientation = .{ .right = SteamAudioScene.point(axes.right), .up = SteamAudioScene.point(axes.up), .ahead = SteamAudioScene.point(axes.ahead) },
        .binaural = if (reverb.panned.load(.monotonic)) phonon.IPL_FALSE else phonon.IPL_TRUE,
    };
    _ = phonon.iplAmbisonicsDecodeEffectApply(room.decode, &decode_params, &room.wet, &room.ears);

    const volume = reverb.volume.load(.monotonic);
    const left = room.ears.data[0];
    const right = room.ears.data[1];
    for (0..room.frame_size) |frame| {
        frames[frame * channels] = left[frame] * volume;
        frames[frame * channels + 1] = right[frame] * volume;
    }
}

fn check(status: phonon.IPLerror) Error!void {
    if (status != phonon.IPL_STATUS_SUCCESS) return error.SteamAudioFailed;
}
