//! One voice's trip through Steam Audio: distance, air absorption, and whatever
//! covers it, then HRTF, or panning on speakers.

const std = @import("std");
const core = @import("core");
const audio = @import("audio");
const phonon = @import("phonon");
const SteamAudioSimulation = @import("SteamAudioSimulation.zig");

const Routes = audio.Routes;
const Spatializer = audio.Spatializer;
const VoiceEffect = audio.VoiceEffect;
const Vec3 = core.math.Vec3;

/// Created and destroyed off the audio thread, as both allocate; `process`
/// neither allocates nor locks. Holds its own reference to `hrtf`.
const SteamAudioVoice = @This();

const bands = phonon.IPL_NUM_BANDS;
const channels = 2;
/// How long cover takes to change, seconds: long enough to hide simulation runs.
const cover_time_constant = 0.03;
/// What a wall leaves of each band of a covered sound's send, before the
/// share: fixed rather than by material, so it reads as next door on any wall.
const covered_send_tone: [bands]f32 = .{ 1, 0.5, 0.25 };
/// A way round this quiet in every band costs nothing and is not heard: -60 dB.
const way_gain_min = 0.001;

pub const Error = error{SteamAudioFailed};

context: phonon.IPLContext,
hrtf: phonon.IPLHRTF,
binaural: phonon.IPLBinauralEffect = null,
panning: phonon.IPLPanningEffect = null,
direct: phonon.IPLDirectEffect = null,
send_direct: phonon.IPLDirectEffect = null,
frame_size: u32,
mono: phonon.IPLAudioBuffer = .{},
filtered: phonon.IPLAudioBuffer = .{},
send_filtered: phonon.IPLAudioBuffer = .{},
ears: phonon.IPLAudioBuffer = .{},
/// Written off the audio thread and read on it. Torn between fields for one
/// block at most, which nobody can hear.
direction: [3]std.atomic.Value(f32) = .{ .init(0), .init(0), .init(-1) },
gain: std.atomic.Value(f32) = .init(1),
spatial_amount: std.atomic.Value(f32) = .init(1),
air_absorption: [bands]std.atomic.Value(f32) = @splat(.init(1)),
interpolation: std.atomic.Value(phonon.IPLHRTFInterpolation) = .init(phonon.IPL_HRTFINTERPOLATION_NEAREST),
panned: std.atomic.Value(bool) = .init(false),
/// Set while a voice is taken; the simulation outlives it, and the audio
/// thread only reads `slot` while the voice is in an `EffectNode`.
simulation: ?*SteamAudioSimulation = null,
slot: ?*SteamAudioSimulation.Slot = null,
/// Jump to the slot's answer on the next block rather than fade to it.
cover_is_new: std.atomic.Value(bool) = .init(false),
/// What the audio thread last applied, fading towards the slot's values.
occlusion: f32 = 1,
transmission: [bands]f32 = @splat(1),
/// Each with effects of its own, as each arrives from its own direction.
ways: [Routes.ways_max]Way = @splat(.{}),
/// How far `occlusion` and `transmission` close on their target in one block.
cover_rate: f32,

/// One way a sound arrives other than straight; see `SteamAudioSimulation.WayRound`.
const Way = struct {
    binaural: phonon.IPLBinauralEffect = null,
    panning: phonon.IPLPanningEffect = null,
    direct: phonon.IPLDirectEffect = null,
    filtered: phonon.IPLAudioBuffer = .{},
    ears: phonon.IPLAudioBuffer = .{},
    /// What the audio thread last applied, fading towards the slot's values.
    gains: [bands]f32 = @splat(0),
    direction: Vec3 = .zero,
};

/// Fills in `voice`, which must not move until `deinit`.
pub fn init(voice: *SteamAudioVoice, context: phonon.IPLContext, hrtf: phonon.IPLHRTF, audio_settings: phonon.IPLAudioSettings) Error!void {
    const block_seconds = @as(f32, @floatFromInt(audio_settings.frameSize)) / @as(f32, @floatFromInt(audio_settings.samplingRate));
    voice.* = .{
        .context = context,
        .hrtf = phonon.iplHRTFRetain(hrtf),
        .frame_size = @intCast(audio_settings.frameSize),
        .cover_rate = 1 - @exp(-block_seconds / cover_time_constant),
    };
    errdefer voice.deinit();
    var settings = audio_settings;
    var binaural_settings: phonon.IPLBinauralEffectSettings = .{ .hrtf = hrtf };
    try check(phonon.iplBinauralEffectCreate(context, &settings, &binaural_settings, &voice.binaural));
    var panning_settings: phonon.IPLPanningEffectSettings = .{ .speakerLayout = .{ .type = phonon.IPL_SPEAKERLAYOUTTYPE_STEREO } };
    try check(phonon.iplPanningEffectCreate(context, &settings, &panning_settings, &voice.panning));
    var direct_settings: phonon.IPLDirectEffectSettings = .{ .numChannels = 1 };
    try check(phonon.iplDirectEffectCreate(context, &settings, &direct_settings, &voice.direct));
    try check(phonon.iplDirectEffectCreate(context, &settings, &direct_settings, &voice.send_direct));
    try check(phonon.iplAudioBufferAllocate(context, 1, audio_settings.frameSize, &voice.mono));
    try check(phonon.iplAudioBufferAllocate(context, 1, audio_settings.frameSize, &voice.filtered));
    try check(phonon.iplAudioBufferAllocate(context, 1, audio_settings.frameSize, &voice.send_filtered));
    try check(phonon.iplAudioBufferAllocate(context, channels, audio_settings.frameSize, &voice.ears));
    for (&voice.ways) |*way| {
        try check(phonon.iplBinauralEffectCreate(context, &settings, &binaural_settings, &way.binaural));
        try check(phonon.iplPanningEffectCreate(context, &settings, &panning_settings, &way.panning));
        try check(phonon.iplDirectEffectCreate(context, &settings, &direct_settings, &way.direct));
        try check(phonon.iplAudioBufferAllocate(context, 1, audio_settings.frameSize, &way.filtered));
        try check(phonon.iplAudioBufferAllocate(context, channels, audio_settings.frameSize, &way.ears));
    }
}

pub fn deinit(voice: *SteamAudioVoice) void {
    for (&voice.ways) |*way| {
        if (way.ears.data != null) phonon.iplAudioBufferFree(voice.context, &way.ears);
        if (way.filtered.data != null) phonon.iplAudioBufferFree(voice.context, &way.filtered);
        if (way.direct != null) phonon.iplDirectEffectRelease(&way.direct);
        if (way.panning != null) phonon.iplPanningEffectRelease(&way.panning);
        if (way.binaural != null) phonon.iplBinauralEffectRelease(&way.binaural);
    }
    if (voice.ears.data != null) phonon.iplAudioBufferFree(voice.context, &voice.ears);
    if (voice.send_filtered.data != null) phonon.iplAudioBufferFree(voice.context, &voice.send_filtered);
    if (voice.filtered.data != null) phonon.iplAudioBufferFree(voice.context, &voice.filtered);
    if (voice.mono.data != null) phonon.iplAudioBufferFree(voice.context, &voice.mono);
    if (voice.send_direct != null) phonon.iplDirectEffectRelease(&voice.send_direct);
    if (voice.direct != null) phonon.iplDirectEffectRelease(&voice.direct);
    if (voice.panning != null) phonon.iplPanningEffectRelease(&voice.panning);
    if (voice.binaural != null) phonon.iplBinauralEffectRelease(&voice.binaural);
    phonon.iplHRTFRelease(&voice.hrtf);
}

/// Clears what is left of the last sound, so its tail cannot reach the next.
pub fn reset(voice: *SteamAudioVoice) void {
    phonon.iplBinauralEffectReset(voice.binaural);
    phonon.iplPanningEffectReset(voice.panning);
    phonon.iplDirectEffectReset(voice.direct);
    phonon.iplDirectEffectReset(voice.send_direct);
    voice.occlusion = 1;
    voice.transmission = @splat(1);
    for (&voice.ways) |*way| {
        phonon.iplBinauralEffectReset(way.binaural);
        phonon.iplPanningEffectReset(way.panning);
        phonon.iplDirectEffectReset(way.direct);
        way.gains = @splat(0);
        way.direction = .zero;
    }
}

pub fn effect(voice: *SteamAudioVoice) VoiceEffect {
    return .{ .ctx = voice, .process = process };
}

/// Ties the voice to `simulation` until `detach`, if it has a slot to spare.
pub fn attach(voice: *SteamAudioVoice, simulation: *SteamAudioSimulation) void {
    voice.slot = simulation.takeSlot() orelse return;
    voice.simulation = simulation;
}

/// Once no `EffectNode` runs the voice.
pub fn detach(voice: *SteamAudioVoice) void {
    const simulation = voice.simulation orelse return;
    simulation.giveSlot(voice.slot.?); // set together by `attach`
    voice.simulation = null;
    voice.slot = null;
}

/// Works out at once what covers the voice; call after `place`, before its first block.
pub fn settle(voice: *SteamAudioVoice) void {
    const simulation = voice.simulation orelse return;
    simulation.settle(voice.slot.?); // set together by `attach`
    voice.cover_is_new.store(true, .monotonic);
}

/// Moves the voice; any thread but the audio thread.
pub fn place(voice: *SteamAudioVoice, placement: Spatializer.Placement) void {
    // The listener's own axes as Steam Audio has them: -Z is ahead.
    voice.direction[0].store(placement.direction.x, .monotonic);
    voice.direction[1].store(placement.direction.y, .monotonic);
    voice.direction[2].store(-placement.direction.z, .monotonic);
    voice.gain.store(placement.gain, .monotonic);
    voice.spatial_amount.store(placement.spatialAmount(), .monotonic);
    voice.panned.store(placement.panned, .monotonic);
    if (voice.simulation) |simulation| {
        const slot = voice.slot.?; // set together by `attach`
        slot.place(placement.position);
        slot.setAttenuation(placement.attenuation);
        simulation.reverb.panned.store(placement.panned, .monotonic);
    }
    voice.interpolation.store(if (placement.precise) phonon.IPL_HRTFINTERPOLATION_BILINEAR else phonon.IPL_HRTFINTERPOLATION_NEAREST, .monotonic);
    var model: phonon.IPLAirAbsorptionModel = .{};
    var absorption: [bands]f32 = undefined;
    phonon.iplAirAbsorptionCalculate(voice.context, .{ .x = placement.distance }, .{}, &model, &absorption);
    for (&voice.air_absorption, absorption) |*band, value| band.store(value, .monotonic);
}

fn process(ctx: *anyopaque, frames: []f32, send: []f32) void {
    const voice: *SteamAudioVoice = @ptrCast(@alignCast(ctx));
    // Steam Audio only takes whole blocks. The graph only makes them, so this is a guard.
    if (frames.len != voice.frame_size * channels) return;
    const mono = voice.mono.data[0];
    for (0..voice.frame_size) |frame| mono[frame] = (frames[frame * channels] + frames[frame * channels + 1]) / 2;

    var direct_params: phonon.IPLDirectEffectParams = .{
        .flags = phonon.IPL_DIRECTEFFECTFLAGS_APPLYDISTANCEATTENUATION | phonon.IPL_DIRECTEFFECTFLAGS_APPLYAIRABSORPTION,
        .distanceAttenuation = voice.gain.load(.monotonic),
    };
    for (&direct_params.airAbsorption, &voice.air_absorption) |*band, *value| band.* = value.load(.monotonic);
    const direction: phonon.IPLVector3 = .{ .x = voice.direction[0].load(.monotonic), .y = voice.direction[1].load(.monotonic), .z = voice.direction[2].load(.monotonic) };
    var send_gains: [bands]f32 = @splat(1);
    if (voice.slot) |slot| {
        voice.updateCover(slot);
        send_gains = voice.gainsHeard();
        direct_params.flags |= phonon.IPL_DIRECTEFFECTFLAGS_APPLYOCCLUSION | phonon.IPL_DIRECTEFFECTFLAGS_APPLYTRANSMISSION;
        direct_params.transmissionType = phonon.IPL_TRANSMISSIONTYPE_FREQDEPENDENT;
        direct_params.occlusion = 0;
        direct_params.transmission = voice.straightGains();
    }
    _ = phonon.iplDirectEffectApply(voice.direct, &direct_params, &voice.mono, &voice.filtered);

    if (send.len == frames.len) voice.fillSend(send, direct_params, send_gains);

    const spatial_amount = voice.spatial_amount.load(.monotonic);
    voice.place3d(voice.binaural, voice.panning, &voice.filtered, &voice.ears, direction, spatial_amount);
    if (voice.slot != null) voice.addWays(direct_params, spatial_amount);
    const left = voice.ears.data[0];
    const right = voice.ears.data[1];
    for (0..voice.frame_size) |frame| {
        frames[frame * channels] = left[frame];
        frames[frame * channels + 1] = right[frame];
    }
}

/// Turns one mono path into two ears, arriving from `direction`.
fn place3d(voice: *const SteamAudioVoice, binaural: phonon.IPLBinauralEffect, panning: phonon.IPLPanningEffect, mono: *phonon.IPLAudioBuffer, ears: *phonon.IPLAudioBuffer, direction: phonon.IPLVector3, spatial_amount: f32) void {
    if (voice.panned.load(.monotonic)) {
        var panning_params: phonon.IPLPanningEffectParams = .{ .direction = panDirection(direction, spatial_amount) };
        _ = phonon.iplPanningEffectApply(panning, &panning_params, mono, ears);
        return;
    }
    var binaural_params: phonon.IPLBinauralEffectParams = .{
        .direction = direction,
        .interpolation = voice.interpolation.load(.monotonic),
        .spatialBlend = spatial_amount,
        .hrtf = voice.hrtf,
    };
    // Nearest interpolation ignores `spatialBlend` on a mono input, so give it the sound twice.
    var both_channels = [channels][*c]f32{ mono.data[0], mono.data[0] };
    var input: phonon.IPLAudioBuffer = .{ .numChannels = channels, .numSamples = mono.numSamples, .data = &both_channels };
    _ = phonon.iplBinauralEffectApply(binaural, &binaural_params, &input, ears);
}

/// Adds each way round to `ears`, each from its own direction, so a sound can
/// be heard through a wall ahead and round its end to one side at once.
fn addWays(voice: *SteamAudioVoice, direct_params: phonon.IPLDirectEffectParams, spatial_amount: f32) void {
    const simulation = voice.simulation orelse return;
    const axes = simulation.listenerAxes();
    const round = 1 - voice.occlusion;
    for (&voice.ways) |*way| {
        var params = direct_params;
        for (&params.transmission, way.gains) |*gain, value| gain.* = @min(value * round, 1);
        if (std.mem.max(f32, &params.transmission) < way_gain_min) continue;
        const seen = axes.apply(way.direction);
        if (seen.lengthSq() == 0) continue;
        const unit = seen.normalized();
        _ = phonon.iplDirectEffectApply(way.direct, &params, &voice.mono, &way.filtered);
        voice.place3d(way.binaural, way.panning, &way.filtered, &way.ears, .{ .x = unit.x, .y = unit.y, .z = -unit.z }, spatial_amount);
        for (0..channels) |channel| {
            const from = way.ears.data[channel];
            const into = voice.ears.data[channel];
            for (0..voice.frame_size) |frame| into[frame] += from[frame];
        }
    }
}

/// Feeds the room all that gets through, `gains_heard`, topped up by the
/// covered share, so a sound nothing reaches the listener from still rings it.
fn fillSend(voice: *SteamAudioVoice, send: []f32, direct_params: phonon.IPLDirectEffectParams, gains_heard: [bands]f32) void {
    const simulation = voice.simulation orelse {
        writeSend(send, voice.filtered.data[0], voice.frame_size);
        return;
    };
    const reverb = &simulation.reverb;
    if (!reverb.enabled.load(.monotonic)) return;
    var send_params = direct_params;
    const share = reverb.covered_share.load(.monotonic);
    for (&send_params.transmission, gains_heard, covered_send_tone) |*gain, heard, tone| gain.* = heard + (1 - heard) * share * tone;
    _ = phonon.iplDirectEffectApply(voice.send_direct, &send_params, &voice.mono, &voice.send_filtered);
    writeSend(send, voice.send_filtered.data[0], voice.frame_size);
}

fn writeSend(send: []f32, mono: [*c]const f32, frame_count: u32) void {
    for (0..frame_count) |frame| {
        send[frame * channels] = mono[frame];
        send[frame * channels + 1] = mono[frame];
    }
}

/// Fades to the slot's answer, which only changes a few dozen times a second.
fn updateCover(voice: *SteamAudioVoice, slot: *const SteamAudioSimulation.Slot) void {
    const rate: f32 = if (voice.cover_is_new.swap(false, .monotonic)) 1 else voice.cover_rate;
    voice.occlusion += (slot.occlusion.load(.monotonic) - voice.occlusion) * rate;
    for (&voice.transmission, &slot.transmission) |*now, *target| now.* += (target.load(.monotonic) - now.*) * rate;
    for (&voice.ways, &slot.ways) |*way, *target| {
        for (&way.gains, &target.gains) |*now, *gain| now.* += (gain.load(.monotonic) - now.*) * rate;
        const heading = target.heading();
        // A way coming out of silence starts where it is, not swinging in from where the last one was.
        const silent = std.mem.max(f32, &way.gains) < way_gain_min;
        way.direction = if (silent) heading else way.direction.add(heading.sub(way.direction).scale(rate));
    }
}

/// What arrives straight through or past what covers the sound.
fn straightGains(voice: *const SteamAudioVoice) [bands]f32 {
    var gains: [bands]f32 = undefined;
    for (&gains, voice.transmission) |*gain, transmission| gain.* = voice.occlusion + (1 - voice.occlusion) * transmission;
    return gains;
}

/// All that reaches the listener by every way together, as power, at most the whole sound.
fn gainsHeard(voice: *const SteamAudioVoice) [bands]f32 {
    var gains = voice.straightGains();
    const round = 1 - voice.occlusion;
    for (&gains, 0..) |*gain, band| {
        var power = gain.* * gain.*;
        for (&voice.ways) |*way| power += (way.gains[band] * round) * (way.gains[band] * round);
        gain.* = @min(@sqrt(power), 1);
    }
    return gains;
}

/// The direction to pan `direction` by, with its sideways part scaled by
/// `spatial_amount`. Stereo panning only reads the angle in the horizontal
/// plane, which also flips under a sound overhead, so this keeps the true
/// sideways part rather than handing that angle over as it is.
fn panDirection(direction: phonon.IPLVector3, spatial_amount: f32) phonon.IPLVector3 {
    const side = direction.x * spatial_amount;
    return .{ .x = side, .y = 0, .z = -@sqrt(1 - @min(side * side, 1)) };
}

fn check(status: phonon.IPLerror) Error!void {
    if (status != phonon.IPL_STATUS_SUCCESS) return error.SteamAudioFailed;
}
