//! Turns a sound into what each ear hears, as a `VoiceEffect` per voice. Plain
//! data crosses it, so any one can be swapped for another; with none, `Mixer` pans
//! with miniaudio's own panner.

const std = @import("std");
const core = @import("core");
const Emitter = @import("Emitter.zig");
const Listener = @import("Listener.zig");
const VoiceEffect = @import("VoiceEffect.zig");

const AcousticGeometry = core.AcousticGeometry;

/// Copies freely; `ctx` must outlive every copy.
const Spatializer = @This();

/// Where a sound is, as the listener hears it.
pub const Placement = struct {
    /// Unit vector towards the sound, in the listener's own axes: +X right, +Y up, +Z ahead.
    direction: core.math.Vec3,
    /// Metres from the listener.
    distance: f32,
    /// How much of its volume is left at `distance`, 0 to 1.
    gain: f32,
    /// Worth more CPU to place exactly: footsteps and the like.
    precise: bool,
    /// Through speakers: pan it, as an HRTF is wrong there.
    panned: bool,
    /// Where the sound is in the world, to find what covers it.
    position: core.math.Vec3,
    /// How the sound fades with distance, to weigh a longer way round.
    attenuation: Emitter.Attenuation,
    /// See `Emitter.centre_radius`.
    centre_radius: f32,

    /// How much `direction` counts, from 0 in the middle of the head to 1 at
    /// `centre_radius` and beyond. Eased, so the edge of the radius is not heard.
    pub fn spatialAmount(placement: Placement) f32 {
        if (!(placement.centre_radius > 0)) return 1;
        const t = std.math.clamp(placement.distance / placement.centre_radius, 0, 1);
        return t * t * (3 - 2 * t);
    }
};

/// How rooms ring and sound finds its way round things.
pub const Reflections = struct {
    /// Whether rooms ring at all.
    reverb: bool = true,
    /// How loud a room rings, 0 to 1.
    reverb_volume: f32 = 1,
    /// How much a fully covered sound still feeds the room, as a share of the
    /// same sound uncovered, 0 to 1.
    reverb_covered_share: f32 = 0.25,
    /// Whether sounds behind walls look for a way round.
    pathing: bool = true,
};

/// One voice's spatialization.
pub const Voice = struct {
    ctx: *anyopaque,
    effect: VoiceEffect,
    /// Takes effect by the next block; any thread but the audio thread.
    place: *const fn (ctx: *anyopaque, placement: Placement) void,
    /// Works out at once what covers the sound, so its first block is right.
    /// Call after `place`; any thread but the audio thread.
    settle: *const fn (ctx: *anyopaque) void,
};

pub const Error = error{SpatializerFailed};

/// Makes a spatializer for mix blocks of `frame_size` frames. Called on the
/// audio worker; `io` is usable from any thread.
pub const Create = *const fn (gpa: std.mem.Allocator, io: std.Io, frame_size: u32) Error!Spatializer;

pub const VTable = struct {
    /// Frees it, once every voice is released.
    destroy: *const fn (ctx: *anyopaque) void,
    /// Gives a voice, reusing a released one if it can. Off the audio thread.
    acquire: *const fn (ctx: *anyopaque) Error!Voice,
    /// Takes `voice` back once no `EffectNode` runs it. Off the audio thread.
    release: *const fn (ctx: *anyopaque, voice: Voice) void,
    /// Starts switching to an HRTF from SOFA file bytes, or to the built-in
    /// one if null, in the background. Copies the bytes before returning.
    useHrtf: *const fn (ctx: *anyopaque, sofa: ?[]const u8) void,
    /// True once, when a switch has finished and every voice must be re-acquired.
    hrtfChanged: *const fn (ctx: *anyopaque) bool,
    /// Replaces what sound can hit, which is only read during the call, or
    /// clears it, with baked sound for that world if there is any. May take a
    /// while. Every voice must be released first, and the `room` node gone.
    setGeometry: *const fn (ctx: *anyopaque, geometry: ?*const AcousticGeometry, acoustics: ?core.acoustics_format.Acoustics) void,
    /// Moves the ears, in the world.
    setListener: *const fn (ctx: *anyopaque, listener: Listener) void,
    /// Moves a body of the geometry, or takes it away if `pose` is null.
    setBodyPose: *const fn (ctx: *anyopaque, index: usize, pose: ?core.math.Pose) void,
    /// Turns working out what covers sounds on or off, and sets how often it runs.
    setOcclusion: *const fn (ctx: *anyopaque, enabled: bool, rate_hz: u32) void,
    /// Sets how rooms ring and whether sound goes round things.
    setReflections: *const fn (ctx: *anyopaque, reflections: Reflections) void,
    /// The effect for the node every voice's send feeds, or null if this world
    /// has no room. The effect is good until the next call or `setGeometry`,
    /// so remove its node first. Ask again after `hrtfChanged`.
    room: *const fn (ctx: *anyopaque) ?VoiceEffect,
    /// Logs what spatializing has cost since the last call.
    logStats: *const fn (ctx: *anyopaque) void,
};

ctx: *anyopaque,
vtable: *const VTable,
