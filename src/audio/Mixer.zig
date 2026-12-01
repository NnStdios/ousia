//! The miniaudio engine and everything playing on it: loaded sounds, voices,
//! and volume. Every call may touch the disk or the audio device, so `Audio`
//! keeps all of it on its worker thread.

const std = @import("std");
const core = @import("core");
const zaudio = @import("zaudio");
const BusNode = @import("BusNode.zig");
const Ducker = @import("Ducker.zig");
const EffectNode = @import("EffectNode.zig");
const Emitter = @import("Emitter.zig");
const Limiter = @import("Limiter.zig");
const Listener = @import("Listener.zig");
const VoiceEffect = @import("VoiceEffect.zig");
const NativeOutput = @import("NativeOutput.zig");
const Sound = @import("Sound.zig");
const Spatializer = @import("Spatializer.zig");

const AcousticGeometry = core.AcousticGeometry;
const log = core.log;

/// Owns the engine and every sound; borrows `vfs`. Free with `deinit`. Only
/// one may exist at a time, as zaudio's allocator is global.
const Mixer = @This();

/// Where the mix goes.
pub const Output = enum {
    /// The system's default playback device.
    system,
    /// Nowhere until read with `mix`; no device needed.
    none,
};

/// Which bus a sound plays on, and so which volume it follows.
pub const Channel = enum {
    effects,
    music,
    voice,
    /// Menus and the like: never placed in the world.
    ui,
};

/// Linear gains, 0 to 1.
pub const Volumes = struct {
    master: f32 = 1,
    effects: f32 = 1,
    music: f32 = 1,
    voice: f32 = 1,
    ui: f32 = 1,
};

/// Settings of the mix's dynamics, which can change while it plays.
pub const Dynamics = struct {
    /// Keep the master bus under the ceiling, at the cost of the limiter's
    /// 1 ms of delay. Off, a mix past full scale clips at the device.
    limiter: bool = false,
    /// Highest level let out of the master bus, linear, 0 to 1.
    limiter_ceiling: f32 = limiter_ceiling_default,
    /// How far a bus turns down for the one it makes way for, 0 to 1.
    ducking_depth: f32 = ducking_depth_default,

    pub const limiter_ceiling_default = 0.97;
    pub const ducking_depth_default = 0.5;
};

/// Decides which sounds survive once `voices_max` is reached.
pub const Priority = enum {
    low,
    normal,
    high,
    /// Footsteps and the like, which players rely on.
    critical,
};

/// Names a playing sound, to move it later. Chosen by the caller; 0 is a
/// sound that will never be moved.
pub const VoiceId = u32;

/// How to start the mixer.
pub const Config = struct {
    output: Output = .system,
    /// Sounds placed in the world go through this; with none, miniaudio's
    /// panner places them, and nothing covers them. Must outlive the mixer.
    spatializer: ?Spatializer = null,
    output_mode: OutputMode = .headphones,
    /// Tried first on `Output.system`, before miniaudio's own device.
    native: ?NativeOutput = null,
    /// Frames in every block the mix runs on, whatever the device delivers.
    period_frames: u32 = default_period_frames,
};

/// What the player listens on, which decides how sounds are placed.
pub const OutputMode = enum {
    /// Each ear hears what it would in the room: right only on headphones.
    headphones,
    /// Plain stereo panning, as an HRTF is wrong through speakers. Sounds are
    /// still covered by walls the same way.
    speakers,
};

/// How to play a sound.
pub const PlayOptions = struct {
    channel: Channel = .effects,
    priority: Priority = .normal,
    /// Its own loudness, linear, on top of its channel's volume.
    volume: f32 = 1,
    /// Speed and pitch together: 2 is an octave up and twice as fast. Anything
    /// but 1 costs this voice a resampler; at 1 it costs nothing.
    pitch: f32 = 1,
    /// Keep the resampler even at a pitch of 1, so `setVoicePitch` can change it.
    pitch_varies: bool = false,
    /// Start over at the end, until `stopAll`.
    loop: bool = false,
    /// Where it plays from, panned and faded around the listener. Null plays
    /// it in the center of the stereo field, wherever the listener is.
    emitter: ?Emitter = null,
};

/// A sound in play, heard or not. Plain data: all it takes to start hearing
/// it again from wherever it has reached by then.
const Track = struct {
    id: VoiceId,
    sequence: u64,
    priority: Priority,
    channel: Channel,
    loop: bool,
    volume: f32,
    pitch: f32,
    /// Runs through miniaudio's resampler, which is what lets its pitch change.
    resampled: bool,
    emitter: ?Emitter,
    source: *const Sound,
    /// Mix time of its first frame, as if it had always played at `pitch`.
    started_frame: u64,
};

/// A track being heard.
const Voice = struct {
    track: Track,
    /// Replaced by a track that matters more, and fading out until it can be freed.
    stopping: bool = false,
    sound: *zaudio.Sound,
    reader: Sound.Reader,
    /// Set together, while a `Spatializer` places this voice.
    spatial: ?Spatializer.Voice = null,
    effects: ?*EffectNode = null,
    /// Placed exactly, as `precise_voices_max` allows.
    precise: bool = false,
};

/// What the device thread needs, on the heap so `Mixer` itself can move.
const Pump = struct {
    engine: *zaudio.Engine,
    /// Since `logStats` last took them.
    busy_ns: std.atomic.Value(u64) = .init(0),
    busy_ns_peak: std.atomic.Value(u64) = .init(0),
    /// Blocks that took longer to mix than they last, an audible dropout.
    late_blocks: std.atomic.Value(u32) = .init(0),
    frames: std.atomic.Value(u64) = .init(0),
    callback_frames: std.atomic.Value(u32) = .init(0),
};

/// Sounds heard at once. Past this, `Priority` and loudness decide which are
/// heard; the others carry on silently and come back when they matter again.
pub const voices_max = 64;
/// Sounds carrying on silently; past this the least important are forgotten.
pub const virtual_voices_max = 512;
/// Voices placed exactly at once: `Priority.critical` ones get it first come,
/// first served. 64 of them missed the deadline in 2% of blocks at 128 frames,
/// as each costs about 4 times a normal one.
const precise_voices_max = 8;
/// Replaced sounds still fading out at once; past this they cut off at once.
const fading_voices_max = 16;
/// Long enough to hide the cut, 5 ms, and short enough to keep voices free.
const fade_frames = 240;
/// What miniaudio's resampler handles without the sound falling apart.
const pitch_min = 0.05;
const pitch_max = 8;
/// Tracks brought back per `updateVoices`, so a crowd arriving costs no spike.
const promotions_per_update_max = 4;
/// How much louder a silent track must be than the one it replaces: without
/// a margin, two sounds at about the same level would keep swapping.
const swap_gain_ratio = 1.5;

/// The shortest block that plays without gaps through SDL's PipeWire path:
/// 64 runs fine here on the CPU side, but dropped about one block in 8 s.
pub const default_period_frames = 128;

const mix_channels = 2;
const mix_sample_rate = Sound.sample_rate;
const mix_sample_rate_float: f32 = mix_sample_rate;
const hrtf_extensions = [_][]const u8{".sofa"};
/// Sounds are already at the mix rate, so a voice only needs the pitch path,
/// the mix's largest cost, when it asks for one: see `PlayOptions.pitch`.
const sound_flags: zaudio.Sound.Flags = .{ .no_pitch = true, .no_spatialization = true };

gpa: std.mem.Allocator,
vfs: *core.Vfs,
engine: *zaudio.Engine,
groups: std.EnumArray(Channel, *zaudio.SoundGroup),
buses: std.EnumArray(Channel, *BusNode),
master: *BusNode,
/// Null on `Output.none`, or until the device is up.
device: ?*zaudio.Device = null,
/// Set instead of `device` once it has opened.
native: ?NativeOutput = null,
pump: ?*Pump = null,
spatializer: ?Spatializer,
/// Where every voice sends to reach the room's reverb; null with no room.
room: ?*EffectNode = null,
output_mode: OutputMode,
listener: Listener = .{},
/// Counts sounds started, to tell oldest from newest.
next_sequence: u64 = 0,
/// Keys are the sound paths given to `load`, owned here.
sounds: std.StringHashMapUnmanaged(*Sound) = .empty,
voices: std.ArrayList(Voice) = .empty,
/// Tracks carrying on silently.
virtual: std.ArrayList(Track) = .empty,

/// Starts the engine on `config.output`, reading sounds from `vfs`. Slow: opens the device.
pub fn init(gpa: std.mem.Allocator, vfs: *core.Vfs, config: Config) (std.mem.Allocator.Error || zaudio.Error)!Mixer {
    zaudio.init(gpa);
    errdefer zaudio.deinit();
    // Without a device of its own, the engine keeps the block size it is
    // given; with one, it would take whatever the device grants instead.
    var engine_config: zaudio.Engine.Config = .init();
    engine_config.no_device = .true32;
    engine_config.channels = mix_channels;
    engine_config.sample_rate = mix_sample_rate;
    engine_config.period_size_in_frames = config.period_frames;
    const engine: *zaudio.Engine = try .create(engine_config);
    errdefer engine.destroy();

    var mixer: Mixer = .{
        .gpa = gpa,
        .vfs = vfs,
        .engine = engine,
        .groups = undefined,
        .buses = undefined,
        .master = undefined,
        .spatializer = config.spatializer,
        .output_mode = config.output_mode,
    };
    try mixer.voices.ensureTotalCapacity(gpa, voices_max + fading_voices_max);
    errdefer mixer.voices.deinit(gpa);
    try mixer.virtual.ensureTotalCapacity(gpa, virtual_voices_max);
    errdefer mixer.virtual.deinit(gpa);
    try mixer.createBuses();
    errdefer mixer.destroyBuses();
    if (config.output == .system) try mixer.startOutput(config);
    return mixer;
}

fn createBuses(mixer: *Mixer) (std.mem.Allocator.Error || zaudio.Error)!void {
    const graph = mixer.engine.asNodeGraphMut();
    mixer.master = try .create(mixer.gpa, graph, .{ .limiter = Limiter.init(.{}, mix_sample_rate_float) });
    errdefer mixer.master.destroy();
    try mixer.master.node.attachOutputBus(0, graph.getEndpointMut(), 0);

    var created: usize = 0;
    errdefer {
        for (std.enums.values(Channel)[0..created]) |channel| {
            mixer.groups.get(channel).destroy();
            mixer.buses.get(channel).destroy();
        }
    }
    for (std.enums.values(Channel)) |channel| {
        const bus: *BusNode = try .create(mixer.gpa, graph, chain(channel));
        errdefer bus.destroy();
        try bus.node.attachOutputBus(0, mixer.master.node, 0);
        const group = try mixer.engine.createSoundGroup(sound_flags, null);
        errdefer group.destroy();
        try group.asNodeMut().attachOutputBus(0, bus.node, 0);
        mixer.buses.set(channel, bus);
        mixer.groups.set(channel, group);
        created += 1;
    }
    mixer.buses.get(.effects).chain.keys = .{ mixer.buses.get(.voice), null };
    mixer.buses.get(.music).chain.keys = .{ mixer.buses.get(.effects), mixer.buses.get(.voice) };
    mixer.setDynamics(.{});
}

/// Effects and speech are evened out, as both swing widely; music is already
/// mixed and UI sounds are short. Music makes way for both, effects for speech.
fn chain(channel: Channel) BusNode.Chain {
    const ducker = Ducker.init(.{}, mix_sample_rate_float);
    return switch (channel) {
        .effects => .{ .compressor = .init(.{}, mix_sample_rate_float), .ducker = ducker },
        .music => .{ .ducker = ducker },
        .voice => .{ .compressor = .init(.{ .threshold_db = -18, .release_ms = 80 }, mix_sample_rate_float) },
        .ui => .{},
    };
}

fn destroyBuses(mixer: *Mixer) void {
    for (mixer.groups.values) |group| group.destroy();
    for (mixer.buses.values) |bus| bus.destroy();
    mixer.master.destroy();
}

fn startOutput(mixer: *Mixer, config: Config) (std.mem.Allocator.Error || zaudio.Error)!void {
    const pump = try mixer.gpa.create(Pump);
    errdefer mixer.gpa.destroy(pump);
    pump.* = .{ .engine = mixer.engine };
    mixer.pump = pump;
    errdefer mixer.pump = null;
    if (config.native) |native| {
        const format: NativeOutput.Format = .{ .channels = mix_channels, .sample_rate = mix_sample_rate, .period_frames = config.period_frames };
        if (native.open(native.ctx, format, renderBlock, pump)) {
            mixer.native = native;
            return;
        } else |err| log.warn(.audio, "native output failed, using miniaudio's: {t}", .{err});
    }
    mixer.device = try startDevice(config.period_frames, pump);
}

fn startDevice(period_frames: u32, pump: *Pump) zaudio.Error!*zaudio.Device {
    var config: zaudio.Device.Config = .init(.playback);
    config.playback.format = .float32;
    config.playback.channels = mix_channels;
    config.sample_rate = mix_sample_rate;
    config.period_size_in_frames = period_frames;
    config.data_callback = pumpBlock;
    config.user_data = pump;
    const device: *zaudio.Device = try .create(null, config);
    errdefer device.destroy();
    try device.start();
    return device;
}

fn pumpBlock(device: *zaudio.Device, out: ?*anyopaque, _: ?*const anyopaque, frame_count: u32) callconv(.c) void {
    const samples: [*]f32 = @ptrCast(@alignCast(out.?)); // float32, as `startDevice` asks for
    renderBlock(device.getUserData().?, samples[0 .. frame_count * mix_channels]); // `startDevice` always sets it
}

fn renderBlock(ctx: *anyopaque, samples: []f32) void {
    const pump: *Pump = @ptrCast(@alignCast(ctx));
    const frame_count: u32 = @intCast(samples.len / mix_channels);
    const start = std.Io.Timestamp.now(std.Options.debug_io, .awake);
    pump.engine.asNodeGraphMut().readPcmFrames(samples.ptr, frame_count, null) catch @memset(samples, 0);
    const busy: u64 = @intCast(start.durationTo(std.Io.Timestamp.now(std.Options.debug_io, .awake)).toNanoseconds());
    _ = pump.busy_ns.fetchAdd(busy, .monotonic);
    _ = pump.busy_ns_peak.fetchMax(busy, .monotonic);
    _ = pump.frames.fetchAdd(frame_count, .monotonic);
    pump.callback_frames.store(frame_count, .monotonic);
    if (busy > @as(u64, frame_count) * std.time.ns_per_s / mix_sample_rate) _ = pump.late_blocks.fetchAdd(1, .monotonic);
}

pub fn deinit(mixer: *Mixer) void {
    if (mixer.native) |native| native.close(native.ctx);
    if (mixer.device) |device| device.destroy();
    if (mixer.pump) |pump| mixer.gpa.destroy(pump);
    mixer.stopAll();
    mixer.dropRoom();
    mixer.voices.deinit(mixer.gpa);
    mixer.virtual.deinit(mixer.gpa);
    mixer.freeSounds();
    mixer.sounds.deinit(mixer.gpa);
    mixer.destroyBuses();
    mixer.engine.destroy();
    zaudio.deinit();
}

fn freeSounds(mixer: *Mixer) void {
    var entries = mixer.sounds.iterator();
    while (entries.next()) |entry| {
        entry.value_ptr.*.deinit(mixer.gpa);
        mixer.gpa.destroy(entry.value_ptr.*);
        mixer.gpa.free(entry.key_ptr.*);
    }
    mixer.sounds.clearRetainingCapacity();
}

/// The sound at absolute VFS `path`, without its extension, loaded on first
/// use and then kept until `reloadSounds`. Null (logged) when missing or unreadable.
pub fn load(mixer: *Mixer, path: []const u8) ?*const Sound {
    if (mixer.sounds.get(path)) |sound| return sound;
    return mixer.loadNew(path) catch |err| {
        log.warn(.audio, "sound {s}: {t}", .{ path, err });
        return null;
    };
}

fn loadNew(mixer: *Mixer, path: []const u8) (Sound.LoadError || error{NotFound})!*const Sound {
    const file = mixer.vfs.readWithExtension(path, &Sound.extensions, mixer.gpa) orelse return error.NotFound;
    const sound = try mixer.gpa.create(Sound);
    errdefer mixer.gpa.destroy(sound);
    sound.* = try .load(mixer.gpa, file.data, .fromExtension(file.extension));
    errdefer sound.deinit(mixer.gpa);
    const key = try mixer.gpa.dupe(u8, path);
    errdefer mixer.gpa.free(key);
    try mixer.sounds.put(mixer.gpa, key, sound);
    return sound;
}

/// Starts the sound at `path` (as for `load`), named `id`. Past `voices_max`
/// the least important of it and the sounds playing carries on silently.
pub fn play(mixer: *Mixer, id: VoiceId, path: []const u8, options: PlayOptions) void {
    mixer.freeFinishedVoices();
    const source = mixer.load(path) orelse return;
    const track: Track = .{
        .id = id,
        .sequence = mixer.next_sequence,
        .priority = options.priority,
        .channel = options.channel,
        .loop = options.loop,
        .volume = options.volume,
        .pitch = std.math.clamp(options.pitch, pitch_min, pitch_max),
        .resampled = options.pitch != 1 or options.pitch_varies,
        .emitter = if (options.channel == .ui) null else options.emitter,
        .source = source,
        .started_frame = mixer.now(),
    };
    mixer.next_sequence += 1;
    if (mixer.audibleVoices() >= voices_max) {
        const victim = mixer.lowestVoice();
        if (!mixer.outranks(track, mixer.voices.items[victim].track)) return mixer.keepSilently(track);
        mixer.silenceVoice(victim);
    }
    mixer.hear(track);
}

/// Keeps what is heard matching what matters most, as sounds end and move.
/// Call it regularly, about 20 times a second.
pub fn updateVoices(mixer: *Mixer) void {
    if (mixer.spatializer) |spatializer| {
        if (spatializer.vtable.hrtfChanged(spatializer.ctx)) {
            mixer.dropRoom();
            mixer.createRoom();
            mixer.placeVoicesAfresh();
        }
    }
    mixer.freeFinishedVoices();
    mixer.forgetFinishedTracks();
    for (0..promotions_per_update_max) |_| {
        const best = mixer.highestTrack() orelse return;
        const track = mixer.virtual.items[best];
        if (mixer.audibleVoices() >= voices_max) {
            const victim = mixer.lowestVoice();
            if (!mixer.worthSwapping(track, mixer.voices.items[victim].track)) return;
            _ = mixer.virtual.swapRemove(best);
            mixer.silenceVoice(victim);
        } else {
            _ = mixer.virtual.swapRemove(best);
        }
        mixer.hear(track);
    }
}

fn now(mixer: *const Mixer) u64 {
    return ma_engine_get_time_in_pcm_frames(mixer.engine);
}
extern fn ma_engine_get_time_in_pcm_frames(engine: *const zaudio.Engine) u64;

fn audibleVoices(mixer: *const Mixer) usize {
    var count: usize = 0;
    for (mixer.voices.items) |voice| count += @intFromBool(!voice.stopping);
    return count;
}

/// How loud a sound is at the listener, ignoring channel volumes, to rank voices.
fn gainHeard(mixer: *const Mixer, track: Track) f32 {
    const source = track.emitter orelse return track.volume;
    return track.volume * source.gainAt(source.position.sub(mixer.listener.position).length());
}

/// Whether `a` should be heard ahead of `b`: priority, then loudness, then the
/// newer one.
fn outranks(mixer: *const Mixer, a: Track, b: Track) bool {
    if (a.priority != b.priority) return @backingInt(a.priority) > @backingInt(b.priority);
    const a_gain = mixer.gainHeard(a);
    const b_gain = mixer.gainHeard(b);
    if (a_gain != b_gain) return a_gain > b_gain;
    return a.sequence > b.sequence;
}

fn worthSwapping(mixer: *const Mixer, silent: Track, heard: Track) bool {
    if (silent.priority != heard.priority) return @backingInt(silent.priority) > @backingInt(heard.priority);
    return mixer.gainHeard(silent) > mixer.gainHeard(heard) * swap_gain_ratio;
}

/// The voice that matters least. Only call with one audible.
fn lowestVoice(mixer: *const Mixer) usize {
    var lowest: ?usize = null;
    for (mixer.voices.items, 0..) |voice, i| {
        if (voice.stopping) continue;
        if (lowest == null or mixer.outranks(mixer.voices.items[lowest.?].track, voice.track)) lowest = i;
    }
    return lowest.?; // callers have `voices_max` audible
}

fn highestTrack(mixer: *const Mixer) ?usize {
    var highest: ?usize = null;
    for (mixer.virtual.items, 0..) |track, i| {
        if (highest == null or mixer.outranks(track, mixer.virtual.items[highest.?])) highest = i;
    }
    return highest;
}

fn lowestTrack(mixer: *const Mixer) usize {
    var lowest: usize = 0;
    for (mixer.virtual.items, 0..) |track, i| {
        if (mixer.outranks(mixer.virtual.items[lowest], track)) lowest = i;
    }
    return lowest;
}

fn framesPlayed(mixer: *const Mixer, track: Track) u64 {
    const elapsed: f64 = @floatFromInt(mixer.now() - track.started_frame);
    return @intFromFloat(elapsed * track.pitch);
}

fn hasEnded(mixer: *const Mixer, track: Track) bool {
    return !track.loop and mixer.framesPlayed(track) >= track.source.frames;
}

/// Frames into its sound that `track` has reached.
fn position(mixer: *const Mixer, track: Track) u64 {
    const played = mixer.framesPlayed(track);
    if (!track.loop) return played;
    return if (track.source.frames == 0) 0 else played % track.source.frames;
}

/// Changes `track`'s pitch without moving where it has reached.
fn repitch(mixer: *const Mixer, track: *Track, pitch: f32) void {
    const played: f64 = @floatFromInt(mixer.framesPlayed(track.*));
    const elapsed: u64 = @intFromFloat(played / pitch);
    track.started_frame = mixer.now() -| elapsed;
    track.pitch = pitch;
}

fn keepSilently(mixer: *Mixer, track: Track) void {
    if (mixer.hasEnded(track)) return;
    if (mixer.virtual.items.len == virtual_voices_max) {
        const lowest = mixer.lowestTrack();
        if (!mixer.outranks(track, mixer.virtual.items[lowest])) return;
        _ = mixer.virtual.swapRemove(lowest);
    }
    mixer.virtual.appendAssumeCapacity(track);
}

fn forgetFinishedTracks(mixer: *Mixer) void {
    var i = mixer.virtual.items.len;
    while (i > 0) {
        i -= 1;
        if (mixer.hasEnded(mixer.virtual.items[i])) _ = mixer.virtual.swapRemove(i);
    }
}

/// Stops hearing a voice, and keeps its track going silently.
fn silenceVoice(mixer: *Mixer, index: usize) void {
    const voice = &mixer.voices.items[index];
    mixer.keepSilently(voice.track);
    if (mixer.voices.items.len < mixer.voices.capacity and ma_sound_stop_with_fade_in_pcm_frames(voice.sound, fade_frames) == .success) {
        voice.stopping = true;
        return;
    }
    mixer.destroyVoice(voice);
    _ = mixer.voices.swapRemove(index);
}
extern fn ma_sound_stop_with_fade_in_pcm_frames(sound: *zaudio.Sound, fade_frames: u64) zaudio.Result;
extern fn ma_node_graph_get_processing_size_in_frames(graph: *const zaudio.NodeGraph) u32;

fn hear(mixer: *Mixer, track: Track) void {
    mixer.startVoice(track) catch |err| log.warn(.audio, "cannot play a sound: {t}", .{err});
}

fn startVoice(mixer: *Mixer, track: Track) (Sound.LoadError || zaudio.Error)!void {
    const reader = try track.source.openReader(mixer.gpa);
    errdefer reader.deinit(mixer.gpa);
    const reached = mixer.position(track);
    if (reached > 0) try reader.dataSource().seekToPCMFrame(reached);
    var flags = sound_flags;
    flags.no_spatialization = track.emitter == null or mixer.usesSpatializer();
    flags.no_pitch = !track.resampled;
    const voice = try mixer.engine.createSoundFromDataSource(reader.dataSource(), flags, mixer.groups.get(track.channel));
    errdefer voice.destroy();
    voice.setLooping(track.loop);
    voice.setVolume(track.volume);
    if (track.resampled) voice.setPitch(track.pitch);
    if (track.emitter) |placed| place(voice, placed);
    if (reached > 0) voice.setFadeInPcmFrames(0, 1, fade_frames);
    var started: Voice = .{ .track = track, .sound = voice, .reader = reader };
    if (mixer.usesSpatializer() and track.emitter != null) mixer.useSpatializer(&started);
    errdefer mixer.stopUsingSpatializer(&started);
    try voice.start();
    mixer.voices.appendAssumeCapacity(started);
}

fn usesSpatializer(mixer: *const Mixer) bool {
    return mixer.spatializer != null;
}

/// Puts `voice` through the spatializer; if it cannot, the panner keeps it.
fn useSpatializer(mixer: *Mixer, voice: *Voice) void {
    mixer.routeThroughSpatializer(voice) catch |err| {
        log.warn(.audio, "panning a sound instead: {t}", .{err});
        voice.sound.setSpatializationEnabled(true);
    };
}

fn routeThroughSpatializer(mixer: *Mixer, voice: *Voice) (Spatializer.Error || std.mem.Allocator.Error || zaudio.Error)!void {
    const spatializer = mixer.spatializer.?; // `usesSpatializer` said so
    const spatial = try spatializer.vtable.acquire(spatializer.ctx);
    errdefer spatializer.vtable.release(spatializer.ctx, spatial);
    const effects: *EffectNode = try .create(mixer.gpa, mixer.engine.asNodeGraphMut(), &.{spatial.effect}, mixer.room != null);
    errdefer effects.destroy();
    try effects.node.attachOutputBus(0, mixer.groups.get(voice.track.channel).asNodeMut(), 0);
    if (mixer.room) |room| try effects.node.attachOutputBus(EffectNode.send_bus, room.node, 0);
    voice.precise = voice.track.priority == .critical and mixer.preciseVoices() < precise_voices_max;
    spatial.place(spatial.ctx, mixer.placement(voice.*));
    spatial.settle(spatial.ctx);
    voice.sound.setSpatializationEnabled(false);
    try voice.sound.asNodeMut().attachOutputBus(0, effects.node, 0);
    voice.spatial = spatial;
    voice.effects = effects;
}

/// Back to the panner; nothing happens to a voice that is not spatialized.
fn stopUsingSpatializer(mixer: *Mixer, voice: *Voice) void {
    if (voice.spatial == null) return;
    voice.sound.asNodeMut().attachOutputBus(0, mixer.groups.get(voice.track.channel).asNodeMut(), 0) catch |err| log.warn(.audio, "cannot reroute a sound: {t}", .{err});
    voice.sound.setSpatializationEnabled(true);
    mixer.freeSpatial(voice);
}

fn preciseVoices(mixer: *const Mixer) usize {
    var count: usize = 0;
    for (mixer.voices.items) |voice| count += @intFromBool(voice.precise);
    return count;
}

fn freeSpatial(mixer: *Mixer, voice: *Voice) void {
    const spatial = voice.spatial orelse return;
    const spatializer = mixer.spatializer.?; // only it hands out `spatial`
    voice.effects.?.destroy(); // `spatial` and `effects` are set together
    spatializer.vtable.release(spatializer.ctx, spatial);
    voice.spatial = null;
    voice.effects = null;
    voice.precise = false;
}

/// After the mode or HRTF changes: sends every placed voice the right way again.
fn placeVoicesAfresh(mixer: *Mixer) void {
    for (mixer.voices.items) |*voice| {
        if (voice.track.emitter == null) continue;
        mixer.stopUsingSpatializer(voice);
        if (mixer.usesSpatializer()) mixer.useSpatializer(voice);
    }
}

/// Where `voice` is from the listener's point of view. It has an emitter.
fn placement(mixer: *const Mixer, voice: Voice) Spatializer.Placement {
    const emitter = voice.track.emitter.?;
    const offset = emitter.position.sub(mixer.listener.position);
    const distance = offset.length();
    return .{
        .direction = if (distance > 0) mixer.listener.axes().apply(offset.normalized()) else .{ .x = 0, .y = 0, .z = 1 },
        .distance = distance,
        .gain = emitter.gainAt(distance),
        .precise = voice.precise,
        .panned = mixer.output_mode == .speakers,
        .position = emitter.position,
        .attenuation = emitter.attenuation,
        .centre_radius = emitter.centre_radius,
    };
}

/// Changes a sound's own volume, heard or not. Ignored once it has ended.
pub fn setVoiceVolume(mixer: *Mixer, id: VoiceId, volume: f32) void {
    for (mixer.voices.items) |*voice| {
        if (voice.track.id != id or voice.stopping) continue;
        voice.sound.setVolume(volume);
        voice.track.volume = volume;
        return;
    }
    for (mixer.virtual.items) |*track| {
        if (track.id == id) track.volume = volume;
    }
}

/// Changes a sound's pitch, heard or not. Ignored once it has ended, and for
/// one that started at a pitch of 1 without `PlayOptions.pitch_varies`.
pub fn setVoicePitch(mixer: *Mixer, id: VoiceId, pitch: f32) void {
    const clamped = std.math.clamp(pitch, pitch_min, pitch_max);
    for (mixer.voices.items) |*voice| {
        if (voice.track.id != id or voice.stopping or !voice.track.resampled) continue;
        voice.sound.setPitch(clamped);
        mixer.repitch(&voice.track, clamped);
        return;
    }
    for (mixer.virtual.items) |*track| {
        if (track.id == id and track.resampled) mixer.repitch(track, clamped);
    }
}

/// Moves a sound in play, heard or not. Ignored once it has ended, and for one
/// that started with no emitter, as it is not placed in the world.
pub fn moveVoice(mixer: *Mixer, id: VoiceId, emitter: Emitter) void {
    for (mixer.voices.items) |*voice| {
        if (voice.track.id != id or voice.stopping or voice.track.emitter == null) continue;
        place(voice.sound, emitter);
        voice.track.emitter = emitter;
        if (voice.spatial) |spatial| spatial.place(spatial.ctx, mixer.placement(voice.*));
        return;
    }
    for (mixer.virtual.items) |*track| {
        if (track.id != id or track.emitter == null) continue;
        track.emitter = emitter;
        return;
    }
}

fn place(voice: *zaudio.Sound, emitter: Emitter) void {
    const attenuation = emitter.attenuation;
    voice.setPosition(miniaudioVector(emitter.position));
    voice.setAttenuationModel(switch (attenuation.falloff) {
        .linear => .linear,
        .inverse => .inverse,
        .exponential => .exponential,
    });
    voice.setMinDistance(attenuation.distance_min);
    voice.setMaxDistance(attenuation.distance_max);
    voice.setRolloff(attenuation.rolloff);
}

/// The engine's listener is right-handed with -Z forward, and no config
/// changes that; ours is left-handed with +Z forward, and only Z differs.
fn miniaudioVector(vector: core.math.Vec3) [3]f32 {
    return .{ vector.x, vector.y, -vector.z };
}

/// Moves the ears; sounds playing pan and fade to match within a few ms.
pub fn setListener(mixer: *Mixer, listener: Listener) void {
    mixer.listener = listener;
    mixer.engine.setListenerPosition(0, miniaudioVector(listener.position));
    mixer.engine.setListenerDirection(0, miniaudioVector(listener.forward));
    if (mixer.spatializer) |spatializer| spatializer.vtable.setListener(spatializer.ctx, listener);
    for (mixer.voices.items) |voice| {
        if (voice.spatial) |spatial| spatial.place(spatial.ctx, mixer.placement(voice));
    }
}

/// Switches how sounds are placed, including those playing.
pub fn setOutputMode(mixer: *Mixer, mode: OutputMode) void {
    if (mode == mixer.output_mode) return;
    mixer.output_mode = mode;
    mixer.placeVoicesAfresh();
}

/// Replaces what sound can hit, or clears it. `geometry` is only read during
/// the call, which takes a while for a big map. `acoustics_path` names the
/// world's baked sound in the VFS; it plays with occlusion alone if there is none.
pub fn setGeometry(mixer: *Mixer, geometry: ?*const AcousticGeometry, acoustics_path: ?[]const u8) void {
    const spatializer = mixer.spatializer orelse return;
    for (mixer.voices.items) |*voice| mixer.stopUsingSpatializer(voice);
    mixer.dropRoom();
    var acoustics = if (geometry) |world| if (acoustics_path) |path| mixer.readAcoustics(world, path) else null else null;
    defer if (acoustics) |*file| file.deinit(mixer.gpa);
    spatializer.vtable.setGeometry(spatializer.ctx, geometry, acoustics);
    spatializer.vtable.setListener(spatializer.ctx, mixer.listener);
    mixer.createRoom();
    mixer.placeVoicesAfresh();
}

/// The baked sound at `path`, if there is any and it was baked from `world`.
fn readAcoustics(mixer: *Mixer, world: *const AcousticGeometry, path: []const u8) ?core.acoustics_format.Acoustics {
    const bytes = mixer.vfs.read(path, mixer.gpa) orelse {
        log.info(.audio, "no baked sound at {s}: playing with occlusion alone", .{path});
        return null;
    };
    defer mixer.gpa.free(bytes);
    var acoustics = core.acoustics_format.decode(mixer.gpa, bytes) catch |err| {
        log.warn(.audio, "cannot read {s}: {t}", .{ path, err });
        return null;
    };
    if (acoustics.header[0].world_hash != world.worldHash()) {
        log.warn(.audio, "{s} was baked from another version of this map: playing with occlusion alone", .{path});
        acoustics.deinit(mixer.gpa);
        return null;
    }
    return acoustics;
}

/// Makes the node every voice sends to, if the spatializer has a room for this
/// world. Its reverb goes out with the effects, under their volume.
fn createRoom(mixer: *Mixer) void {
    const spatializer = mixer.spatializer orelse return;
    const effect = spatializer.vtable.room(spatializer.ctx) orelse return;
    const room: *EffectNode = EffectNode.create(mixer.gpa, mixer.engine.asNodeGraphMut(), &.{effect}, false) catch |err| {
        log.warn(.audio, "no reverb: {t}", .{err});
        return;
    };
    room.node.attachOutputBus(0, mixer.groups.get(.effects).asNodeMut(), 0) catch |err| {
        log.warn(.audio, "no reverb: {t}", .{err});
        room.destroy();
        return;
    };
    mixer.room = room;
}

fn dropRoom(mixer: *Mixer) void {
    const room = mixer.room orelse return;
    room.destroy();
    mixer.room = null;
}

/// Moves a body of the geometry, or takes it away if `pose` is null.
pub fn setBodyPose(mixer: *Mixer, index: usize, pose: ?core.math.Pose) void {
    const spatializer = mixer.spatializer orelse return;
    spatializer.vtable.setBodyPose(spatializer.ctx, index, pose);
}

/// Turns working out what covers sounds on or off, and sets how often it runs.
pub fn setOcclusion(mixer: *Mixer, enabled: bool, rate_hz: u32) void {
    const spatializer = mixer.spatializer orelse return;
    spatializer.vtable.setOcclusion(spatializer.ctx, enabled, rate_hz);
}

/// Sets how rooms ring and whether sound goes round things.
pub fn setReflections(mixer: *Mixer, reflections: Spatializer.Reflections) void {
    const spatializer = mixer.spatializer orelse return;
    spatializer.vtable.setReflections(spatializer.ctx, reflections);
}

/// Starts switching to the SOFA file at `path`, given without its extension,
/// or to the built-in HRTF if it is empty. Sounds keep playing on the old one
/// until `updateVoices` finds the new one ready.
pub fn setHrtf(mixer: *Mixer, path: []const u8) void {
    const spatializer = mixer.spatializer orelse return;
    if (path.len == 0) return spatializer.vtable.useHrtf(spatializer.ctx, null);
    const file = mixer.vfs.readWithExtension(path, &hrtf_extensions, mixer.gpa) orelse return log.warn(.audio, "no HRTF at {s}", .{path});
    defer mixer.gpa.free(file.data);
    spatializer.vtable.useHrtf(spatializer.ctx, file.data);
}

/// Stops everything playing, at once.
pub fn stopAll(mixer: *Mixer) void {
    for (mixer.voices.items) |*voice| mixer.destroyVoice(voice);
    mixer.voices.clearRetainingCapacity();
    mixer.virtual.clearRetainingCapacity();
}

/// Stops everything playing, as playing sounds read the memory of loaded
/// ones, and forgets those, so each is read again from the VFS when next used.
pub fn reloadSounds(mixer: *Mixer) void {
    mixer.stopAll();
    mixer.freeSounds();
}

pub fn setVolumes(mixer: *Mixer, volumes: Volumes) void {
    mixer.engine.setVolume(volumes.master) catch |err| log.warn(.audio, "cannot set the volume: {t}", .{err});
    mixer.groups.get(.effects).setVolume(volumes.effects);
    mixer.groups.get(.music).setVolume(volumes.music);
    mixer.groups.get(.voice).setVolume(volumes.voice);
    mixer.groups.get(.ui).setVolume(volumes.ui);
}

pub fn setDynamics(mixer: *Mixer, dynamics: Dynamics) void {
    mixer.master.limiter_enabled.store(dynamics.limiter, .monotonic);
    mixer.master.limiter_ceiling.store(dynamics.limiter_ceiling, .monotonic);
    for (mixer.buses.values) |bus| bus.ducking_depth.store(dynamics.ducking_depth, .monotonic);
}

/// Logs block size, voices, and what the mix has cost since the last call.
pub fn logStats(mixer: *Mixer) void {
    if (mixer.spatializer) |spatializer| spatializer.vtable.logStats(spatializer.ctx);
    const pump = mixer.pump orelse return log.info(.audio, "no device: nothing to report", .{});
    const frames = pump.frames.swap(0, .monotonic);
    const busy_ns = pump.busy_ns.swap(0, .monotonic);
    const peak_ns = pump.busy_ns_peak.swap(0, .monotonic);
    const budget_ns = @as(f64, @floatFromInt(frames)) * 1e9 / mix_sample_rate;
    const percent = if (frames == 0) 0 else 100 * @as(f64, @floatFromInt(busy_ns)) / budget_ns;
    log.info(.audio, "block {d} frames, device {d} frames, {d} voices heard, {d} silent, mix {d:.1}% of real time, slowest block {d:.2} ms, {d} late", .{
        ma_node_graph_get_processing_size_in_frames(mixer.engine.asNodeGraph()),
        pump.callback_frames.load(.monotonic),
        mixer.audibleVoices(),
        mixer.virtual.items.len,
        percent,
        @as(f64, @floatFromInt(peak_ns)) / 1e6,
        pump.late_blocks.swap(0, .monotonic),
    });
}

fn freeFinishedVoices(mixer: *Mixer) void {
    var i = mixer.voices.items.len;
    while (i > 0) {
        i -= 1;
        const voice = &mixer.voices.items[i];
        const finished = if (voice.stopping) !voice.sound.isPlaying() else voice.sound.isAtEnd();
        if (finished) {
            mixer.destroyVoice(voice);
            _ = mixer.voices.swapRemove(i);
        }
    }
}

fn destroyVoice(mixer: *Mixer, voice: *Voice) void {
    voice.sound.destroy();
    mixer.freeSpatial(voice);
    voice.reader.deinit(mixer.gpa);
}

/// Pulls `out.len / 2` stereo frames through the engine: `Output.none` only.
pub fn mix(mixer: *Mixer, out: []f32) zaudio.Error!void {
    try mixer.engine.asNodeGraphMut().readPcmFrames(out.ptr, out.len / mix_channels, null);
}

const testing = std.testing;

fn loudest(samples: []const f32) f32 {
    var peak: f32 = 0;
    for (samples) |sample| peak = @max(peak, @abs(sample));
    return peak;
}

const Ears = struct { left: f32, right: f32 };

fn loudestPerEar(samples: []const f32) Ears {
    var ears: Ears = .{ .left = 0, .right = 0 };
    for (0..samples.len / mix_channels) |frame| {
        ears.left = @max(ears.left, @abs(samples[frame * mix_channels]));
        ears.right = @max(ears.right, @abs(samples[frame * mix_channels + 1]));
    }
    return ears;
}

/// The levels once any gain change from the last call has settled.
fn settledEars(mixer: *Mixer) !Ears {
    var out: [4800]f32 = undefined;
    for (0..2) |_| try mixer.mix(&out);
    return loudestPerEar(&out);
}

const TestGame = struct {
    tmp: testing.TmpDir,
    source: core.Vfs.DirSource,
    vfs: core.Vfs,

    fn init(game: *TestGame) !void {
        game.tmp = testing.tmpDir(.{});
        const io = testing.io;
        try game.tmp.dir.writeFile(io, .{ .sub_path = "tone.flac", .data = @import("test_flac").data });
        try game.tmp.dir.writeFile(io, .{ .sub_path = "other.opus", .data = @import("test_opus").data });
        game.source = .{ .io = io, .dir = game.tmp.dir };
        game.vfs = .init(testing.allocator);
        try game.vfs.mount("/", game.source.source());
    }

    fn deinit(game: *TestGame) void {
        game.vfs.deinit();
        game.tmp.cleanup();
    }
};

test "a sound reaches the mix by its path alone, and its voice is freed once it ends" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    var out: [4800]f32 = undefined;
    for ([_][]const u8{ "/tone", "/other" }) |path| {
        mixer.play(0, path, .{});
        try testing.expectEqual(1, mixer.voices.items.len);
        try mixer.mix(&out);
        try testing.expect(loudest(&out) > 0.1);
        for (0..12) |_| try mixer.mix(&out);
        mixer.freeFinishedVoices();
        try testing.expectEqual(0, mixer.voices.items.len);
    }
}

test "a looping sound keeps playing past its end" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    mixer.play(0, "/other", .{ .loop = true });
    var out: [4800]f32 = undefined;
    for (0..12) |_| try mixer.mix(&out);
    mixer.freeFinishedVoices();
    try testing.expectEqual(1, mixer.voices.items.len);
    try testing.expect(loudest(&out) > 0.1);
}

test "each channel follows its own volume and the master" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();
    var out: [4800]f32 = undefined;

    mixer.setVolumes(.{ .effects = 0 });
    for (0..2) |_| {
        mixer.play(0, "/tone", .{ .channel = .effects, .loop = true });
        for (0..2) |_| try mixer.mix(&out);
        try testing.expectEqual(0, loudest(&out));
        mixer.setVolumes(.{ .master = 0 });
        mixer.stopAll();
        mixer.play(0, "/tone", .{ .channel = .music, .loop = true });
        for (0..2) |_| try mixer.mix(&out);
        try testing.expectEqual(0, loudest(&out));
        mixer.stopAll();
    }
    mixer.setVolumes(.{ .music = 0 });
    mixer.play(0, "/tone", .{ .channel = .effects, .loop = true });
    try mixer.mix(&out);
    try testing.expect(loudest(&out) > 0.1);
}

test "plays past the voice limit keep it, a missing sound plays nothing" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    mixer.play(0, "/missing", .{});
    try testing.expectEqual(0, mixer.voices.items.len);
    for (0..voices_max + 1) |_| mixer.play(0, "/tone", .{});
    try testing.expectEqual(voices_max, mixer.audibleVoices());
    try testing.expectEqual(1, mixer.sounds.count());
}

test "reloading stops what plays and reads each sound again, finding a mount's override" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    mixer.play(0, "/tone", .{});
    try game.tmp.dir.createDirPath(testing.io, "override");
    try game.tmp.dir.writeFile(testing.io, .{ .sub_path = "override/tone.opus", .data = @import("test_opus").data });
    var override: core.Vfs.DirSource = .{ .io = testing.io, .dir = try game.tmp.dir.openDir(testing.io, "override", .{}) };
    defer override.dir.close(testing.io);
    try game.vfs.mount("/", override.source());
    try testing.expectEqual(.flac, mixer.load("/tone").?.format);

    mixer.reloadSounds();
    try testing.expectEqual(0, mixer.voices.items.len);
    try testing.expectEqual(0, mixer.sounds.count());
    try testing.expectEqual(.opus, mixer.load("/tone").?.format);
}

test "a sound pans by where the listener faces, in the game's left-handed world" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    const east: Emitter = .{ .position = .{ .x = 5, .y = 0, .z = 0 } };
    mixer.play(0, "/tone", .{ .loop = true, .emitter = east });

    const facing_north = try settledEars(&mixer);
    try testing.expect(facing_north.right > facing_north.left * 2);

    mixer.setListener(.{ .forward = .{ .x = 0, .y = 0, .z = -1 } });
    const facing_south = try settledEars(&mixer);
    try testing.expect(facing_south.left > facing_south.right * 2);

    mixer.setListener(.{ .forward = .{ .x = 1, .y = 0, .z = 0 } });
    const facing_east = try settledEars(&mixer);
    try testing.expectApproxEqAbs(facing_east.left, facing_east.right, 0.01);
    try testing.expect(facing_east.left > 0.01); // the tone decays as it plays, so levels only compare within one read

    mixer.setListener(.{ .position = .{ .x = 10, .y = 0, .z = 0 } });
    const walked_past = try settledEars(&mixer);
    try testing.expect(walked_past.left > walked_past.right * 2);
}

test "a sound with no emitter stays centered wherever the listener goes" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    mixer.setListener(.{ .position = .{ .x = 1000, .y = 0, .z = 0 }, .forward = .{ .x = 1, .y = 0, .z = 0 } });
    mixer.play(0, "/tone", .{ .loop = true });
    const ears = try settledEars(&mixer);
    try testing.expect(ears.left > 0.1);
    try testing.expectApproxEqAbs(ears.left, ears.right, 1e-6);
}

test "a sound fades with distance by its attenuation" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    const attenuation: Emitter.Attenuation = .{ .distance_min = 2, .distance_max = 12 };
    const levels = [_]struct { z: f32, level: f32 }{ .{ .z = 1, .level = 1 }, .{ .z = 2, .level = 1 }, .{ .z = 7, .level = 0.5 }, .{ .z = 12, .level = 0 }, .{ .z = 50, .level = 0 } };
    mixer.play(0, "/tone", .{ .loop = true, .emitter = .{ .position = .{ .x = 0, .y = 0, .z = levels[0].z }, .attenuation = attenuation } });
    const full = (try settledEars(&mixer)).left;
    try testing.expect(full > 0.1);
    for (levels) |expected| {
        mixer.stopAll();
        mixer.play(0, "/tone", .{ .loop = true, .emitter = .{ .position = .{ .x = 0, .y = 0, .z = expected.z }, .attenuation = attenuation } });
        try testing.expectApproxEqAbs(expected.level * full, (try settledEars(&mixer)).left, 0.01);
    }
}

test "a sound out of range is silent from its very first sample" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    mixer.play(0, "/tone", .{ .emitter = .{ .position = .{ .x = 100, .y = 0, .z = 0 } } });
    var out: [4800]f32 = undefined;
    try mixer.mix(&out);
    try testing.expectEqual(0, loudest(&out));
}

test "a sound on top of the listener plays, with nothing to pan by" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    const here: core.math.Vec3 = .{ .x = 3, .y = 1, .z = 2 };
    mixer.setListener(.{ .position = here });
    mixer.play(0, "/tone", .{ .loop = true, .emitter = .{ .position = here } });
    const ears = try settledEars(&mixer);
    try testing.expect(ears.left > 0.1);
    try testing.expectApproxEqAbs(ears.left, ears.right, 1e-6);
}

/// Sign changes per second in the left channel, which tracks a tone's pitch.
fn crossingsIn(samples: []const f32) usize {
    var crossings: usize = 0;
    var frame: usize = mix_channels;
    while (frame < samples.len) : (frame += mix_channels) {
        crossings += @intFromBool((samples[frame] < 0) != (samples[frame - mix_channels] < 0));
    }
    return crossings;
}

test "a sound's own volume scales it, and can change while it plays" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    var out: [2400]f32 = undefined;
    mixer.play(1, "/tone", .{ .channel = .music, .loop = true });
    for (0..2) |_| try mixer.mix(&out);
    const full = loudest(&out);
    mixer.stopAll();

    mixer.play(2, "/tone", .{ .channel = .music, .loop = true, .volume = 0.25 });
    for (0..2) |_| try mixer.mix(&out);
    try testing.expectApproxEqRel(full * 0.25, loudest(&out), 0.05);

    mixer.setVoiceVolume(2, 0);
    for (0..2) |_| try mixer.mix(&out);
    try testing.expect(loudest(&out) < 1e-3);
}

test "a sound at twice the pitch sounds an octave up and ends in half the time" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    var out: [4800]f32 = undefined;
    mixer.play(1, "/tone", .{ .channel = .music });
    try mixer.mix(&out);
    const normal = crossingsIn(&out);
    mixer.stopAll();

    mixer.play(2, "/tone", .{ .channel = .music, .pitch = 2 });
    try mixer.mix(&out);
    try testing.expectApproxEqRel(@as(f32, @floatFromInt(normal * 2)), @as(f32, @floatFromInt(crossingsIn(&out))), 0.1);

    const length = mixer.voices.items[0].track.source.frames;
    while (mixer.framesPlayed(mixer.voices.items[0].track) < length + 2400) try mixer.mix(&out);
    mixer.freeFinishedVoices();
    try testing.expectEqual(0, mixer.voices.items.len);
}

test "a sound only pays for the pitch path when it asks for it" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    mixer.play(1, "/tone", .{});
    mixer.play(2, "/tone", .{ .pitch = 1.1 });
    mixer.play(3, "/tone", .{ .pitch_varies = true });
    try testing.expect(!mixer.voices.items[0].track.resampled);
    try testing.expect(mixer.voices.items[1].track.resampled);
    try testing.expect(mixer.voices.items[2].track.resampled);

    mixer.setVoicePitch(1, 2);
    try testing.expectEqual(1, mixer.voices.items[0].track.pitch);
    mixer.setVoicePitch(3, 2);
    try testing.expectEqual(2, mixer.voices.items[2].track.pitch);
}

test "a silent pitched sound keeps time at its own speed" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    for (0..voices_max) |_| mixer.play(0, "/tone", .{ .loop = true, .priority = .critical });
    mixer.play(1, "/tone", .{ .pitch = 0.5, .pitch_varies = true });
    const track = &mixer.virtual.items[0];
    var out: [4800]f32 = undefined;
    for (0..4) |_| try mixer.mix(&out);
    const before = mixer.framesPlayed(track.*);
    try testing.expectApproxEqRel(@as(f32, 4800), @as(f32, @floatFromInt(before)), 0.01);

    mixer.setVoicePitch(1, 2);
    try testing.expectApproxEqRel(@as(f32, @floatFromInt(before)), @as(f32, @floatFromInt(mixer.framesPlayed(track.*))), 0.01);
}

test "the mix runs on blocks of exactly the size asked for" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none, .period_frames = 128 });
    defer mixer.deinit();
    try testing.expectEqual(128, ma_node_graph_get_processing_size_in_frames(mixer.engine.asNodeGraph()));
}

test "a moving sound tracks its emitter" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    mixer.play(7, "/tone", .{ .loop = true, .emitter = .{ .position = .{ .x = 5, .y = 0, .z = 0 } } });
    const east = try settledEars(&mixer);
    try testing.expect(east.right > east.left * 2);

    mixer.moveVoice(7, .{ .position = .{ .x = -5, .y = 0, .z = 0 } });
    const west = try settledEars(&mixer);
    try testing.expect(west.left > west.right * 2);

    mixer.moveVoice(8, .{ .position = .{ .x = 5, .y = 0, .z = 0 } });
    const unmoved = try settledEars(&mixer);
    try testing.expect(unmoved.left > unmoved.right * 2);
}

test "a sound on the ui channel is never placed in the world" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    mixer.play(1, "/tone", .{ .channel = .ui, .loop = true, .emitter = .{ .position = .{ .x = 500, .y = 0, .z = 0 } } });
    const ears = try settledEars(&mixer);
    try testing.expect(ears.left > 0.1);
    try testing.expectApproxEqAbs(ears.left, ears.right, 1e-6);
}

fn hasVoice(mixer: *const Mixer, id: VoiceId) bool {
    for (mixer.voices.items) |voice| {
        if (voice.track.id == id and !voice.stopping) return true;
    }
    return false;
}

fn hasSilentTrack(mixer: *const Mixer, id: VoiceId) bool {
    for (mixer.virtual.items) |track| {
        if (track.id == id) return true;
    }
    return false;
}

test "an important sound replaces the least important one when voices run out" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    mixer.play(1, "/tone", .{ .loop = true, .priority = .low });
    for (0..voices_max - 1) |_| mixer.play(0, "/tone", .{ .loop = true });
    mixer.play(2, "/tone", .{ .loop = true, .priority = .critical });
    try testing.expect(hasVoice(&mixer, 2));
    try testing.expect(hasSilentTrack(&mixer, 1));
    try testing.expectEqual(voices_max, mixer.audibleVoices());
}

test "a sound past the limit comes back when a voice ends, from where it has reached" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    for (0..voices_max) |_| mixer.play(0, "/tone", .{ .priority = .high });
    mixer.play(1, "/tone", .{ .loop = true });
    try testing.expect(hasSilentTrack(&mixer, 1));
    const started = mixer.virtual.items[0].started_frame;
    const length = mixer.virtual.items[0].source.frames;

    var out: [4800]f32 = undefined;
    while (mixer.now() - started < length + 2400) try mixer.mix(&out);
    mixer.updateVoices();
    try testing.expect(hasVoice(&mixer, 1));
    const reached = try mixer.voices.items[0].reader.dataSource().getCursorInPCMFrames();
    try testing.expectEqual((mixer.now() - started) % length, reached);
}

test "a silent sound the listener walks up to takes over from a distant one" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    const here: Emitter = .{ .position = .{ .x = 1, .y = 0, .z = 0 } };
    const there: Emitter = .{ .position = .{ .x = 1000, .y = 0, .z = 0 } };
    for (0..voices_max) |_| mixer.play(0, "/tone", .{ .loop = true, .emitter = here });
    mixer.play(1, "/tone", .{ .loop = true, .emitter = there });
    try testing.expect(hasSilentTrack(&mixer, 1));

    mixer.setListener(.{ .position = there.position, .forward = .{ .x = 0, .y = 0, .z = 1 } });
    mixer.updateVoices();
    try testing.expect(hasVoice(&mixer, 1));
    try testing.expectEqual(voices_max, mixer.audibleVoices());
}

test "a silent sound can be moved, ends on time, and stops with the rest" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    for (0..voices_max) |_| mixer.play(0, "/tone", .{ .loop = true, .priority = .critical });
    mixer.play(1, "/tone", .{ .emitter = .{ .position = .zero } });
    mixer.play(2, "/tone", .{ .loop = true, .emitter = .{ .position = .zero } });

    mixer.moveVoice(1, .{ .position = .{ .x = 3, .y = 0, .z = 0 } });
    for (mixer.virtual.items) |track| {
        if (track.id == 1) try testing.expectEqual(3, track.emitter.?.position.x);
    }

    var out: [4800]f32 = undefined;
    for (0..12) |_| try mixer.mix(&out);
    mixer.updateVoices();
    try testing.expect(!hasSilentTrack(&mixer, 1));
    try testing.expect(hasSilentTrack(&mixer, 2));

    mixer.stopAll();
    try testing.expectEqual(0, mixer.virtual.items.len);
}

test "the silent list stays bounded, keeping the sounds that matter" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    for (0..voices_max) |_| mixer.play(0, "/tone", .{ .loop = true, .priority = .critical });
    for (0..virtual_voices_max) |_| mixer.play(0, "/tone", .{ .loop = true, .priority = .low });
    mixer.play(1, "/tone", .{ .loop = true, .priority = .high });
    try testing.expectEqual(virtual_voices_max, mixer.virtual.items.len);
    try testing.expect(hasSilentTrack(&mixer, 1));
}

test "a sound never replaces one of higher priority" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    for (0..voices_max) |_| mixer.play(0, "/tone", .{ .loop = true, .priority = .critical });
    mixer.play(1, "/tone", .{ .loop = true });
    try testing.expect(hasSilentTrack(&mixer, 1));
}

test "among equal priorities the quietest goes silent, and a quieter newcomer stays silent" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    const far: Emitter = .{ .position = .{ .x = 20, .y = 0, .z = 0 } };
    const near: Emitter = .{ .position = .{ .x = 2, .y = 0, .z = 0 } };
    const farthest: Emitter = .{ .position = .{ .x = 30, .y = 0, .z = 0 } };
    mixer.play(1, "/tone", .{ .loop = true, .emitter = far });
    for (0..voices_max - 1) |_| mixer.play(0, "/tone", .{ .loop = true, .emitter = near });

    mixer.play(2, "/tone", .{ .loop = true, .emitter = farthest });
    try testing.expect(hasSilentTrack(&mixer, 2));
    try testing.expect(hasVoice(&mixer, 1));

    mixer.play(3, "/tone", .{ .loop = true, .emitter = near });
    try testing.expect(hasVoice(&mixer, 3));
    try testing.expect(hasSilentTrack(&mixer, 1));
}

test "a replaced voice fades out and is then freed" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();

    for (0..voices_max + 1) |_| mixer.play(0, "/tone", .{ .loop = true });
    try testing.expectEqual(voices_max + 1, mixer.voices.items.len);
    var out: [4800]f32 = undefined;
    try mixer.mix(&out);
    mixer.freeFinishedVoices();
    try testing.expectEqual(voices_max, mixer.voices.items.len);
}

test "with the limiter on, a loud burst of every voice at once never clips" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();
    mixer.setDynamics(.{ .limiter = true });

    for (0..voices_max) |_| mixer.play(0, "/tone", .{ .channel = .ui, .loop = true });
    var out: [9600]f32 = undefined;
    for (0..4) |_| {
        try mixer.mix(&out);
        try testing.expect(loudest(&out) <= Dynamics.limiter_ceiling_default);
        try testing.expect(loudest(&out) > 0.5);
    }
}

test "music ducks while speech plays, and comes back after" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();
    var out: [4800]f32 = undefined;

    // A second looped voice would hide the music's level, so measure the bus itself.
    const music = mixer.buses.get(.music);
    mixer.play(0, "/tone", .{ .channel = .music, .loop = true });
    for (0..4) |_| try mixer.mix(&out);
    try testing.expectEqual(1, music.chain.ducker.?.gain);

    mixer.play(1, "/tone", .{ .channel = .voice, .loop = true });
    for (0..2) |_| try mixer.mix(&out);
    try testing.expectApproxEqAbs(0.5, music.chain.ducker.?.gain, 0.01);

    mixer.stopAll();
    mixer.play(0, "/tone", .{ .channel = .music, .loop = true });
    for (0..40) |_| try mixer.mix(&out);
    try testing.expect(music.chain.ducker.?.gain > 0.95);
}

test "the ducking depth takes effect while sound plays" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var mixer = try Mixer.init(testing.allocator, &game.vfs, .{ .output = .none });
    defer mixer.deinit();
    var out: [4800]f32 = undefined;

    mixer.setDynamics(.{ .ducking_depth = 0 });
    mixer.play(0, "/tone", .{ .channel = .voice, .loop = true });
    mixer.play(0, "/tone", .{ .channel = .music, .loop = true });
    for (0..2) |_| try mixer.mix(&out);
    try testing.expectEqual(1, mixer.buses.get(.music).chain.ducker.?.gain);
}

/// Silences the left ear, so what went through it shows.
const RightEarOnly = struct {
    places: u32 = 0,
    released: u32 = 0,

    const vtable: Spatializer.VTable = .{
        .destroy = ignoreDestroy,
        .acquire = acquire,
        .release = release,
        .useHrtf = useHrtf,
        .hrtfChanged = hrtfChanged,
        .setGeometry = ignoreGeometry,
        .setListener = ignoreListener,
        .setBodyPose = ignoreBodyPose,
        .setOcclusion = ignoreOcclusion,
        .setReflections = ignoreReflections,
        .room = noRoom,
        .logStats = ignoreStats,
    };

    fn mixer(spatializer: *RightEarOnly, game: *TestGame) !Mixer {
        return .init(testing.allocator, &game.vfs, .{ .output = .none, .spatializer = .{ .ctx = spatializer, .vtable = &vtable } });
    }

    fn acquire(ctx: *anyopaque) Spatializer.Error!Spatializer.Voice {
        return .{ .ctx = ctx, .effect = .{ .ctx = ctx, .process = process }, .place = placeVoice, .settle = settle };
    }

    fn release(ctx: *anyopaque, _: Spatializer.Voice) void {
        const spatializer: *RightEarOnly = @ptrCast(@alignCast(ctx));
        spatializer.released += 1;
    }

    fn useHrtf(_: *anyopaque, _: ?[]const u8) void {}

    fn ignoreGeometry(_: *anyopaque, _: ?*const AcousticGeometry, _: ?core.acoustics_format.Acoustics) void {}

    fn ignoreListener(_: *anyopaque, _: Listener) void {}

    fn ignoreReflections(_: *anyopaque, _: Spatializer.Reflections) void {}

    fn noRoom(_: *anyopaque) ?VoiceEffect {
        return null;
    }

    fn ignoreBodyPose(_: *anyopaque, _: usize, _: ?core.math.Pose) void {}

    fn ignoreOcclusion(_: *anyopaque, _: bool, _: u32) void {}

    fn ignoreDestroy(_: *anyopaque) void {}

    fn ignoreStats(_: *anyopaque) void {}

    fn settle(_: *anyopaque) void {}

    fn hrtfChanged(_: *anyopaque) bool {
        return false;
    }

    fn placeVoice(ctx: *anyopaque, _: Spatializer.Placement) void {
        const spatializer: *RightEarOnly = @ptrCast(@alignCast(ctx));
        spatializer.places += 1;
    }

    fn ignorePlace(_: *anyopaque, _: Spatializer.Placement) void {}

    fn process(_: *anyopaque, frames: []f32, _: []f32) void {
        for (0..frames.len / mix_channels) |frame| frames[frame * mix_channels] = 0;
    }
};

/// Sends a voice to the room and nothing straight on, and the room passes it
/// on, so anything heard came through the send.
const SendOnly = struct {
    room_runs: u32 = 0,

    const vtable: Spatializer.VTable = vtable: {
        var table = RightEarOnly.vtable;
        table.acquire = acquire;
        table.release = release;
        table.room = room;
        break :vtable table;
    };

    fn acquire(ctx: *anyopaque) Spatializer.Error!Spatializer.Voice {
        return .{ .ctx = ctx, .effect = .{ .ctx = ctx, .process = process }, .place = RightEarOnly.ignorePlace, .settle = RightEarOnly.settle };
    }

    fn release(_: *anyopaque, _: Spatializer.Voice) void {}

    fn process(_: *anyopaque, frames: []f32, send: []f32) void {
        @memcpy(send, frames);
        @memset(frames, 0);
    }

    fn room(ctx: *anyopaque) ?VoiceEffect {
        return .{ .ctx = ctx, .process = roomProcess };
    }

    fn roomProcess(ctx: *anyopaque, _: []f32, _: []f32) void {
        const spatializer: *SendOnly = @ptrCast(@alignCast(ctx));
        spatializer.room_runs += 1;
    }
};

test "what a voice sends reaches the room's node and out through the effects" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var spatializer: SendOnly = .{};
    var mixer: Mixer = try .init(testing.allocator, &game.vfs, .{ .output = .none, .spatializer = .{ .ctx = &spatializer, .vtable = &SendOnly.vtable } });
    defer mixer.deinit();
    mixer.setGeometry(null, null);
    try testing.expect(mixer.room != null);

    mixer.play(1, "/tone", .{ .emitter = .{ .position = .{ .x = 0, .y = 0, .z = 1 } }, .loop = true });
    const ears = try settledEars(&mixer);
    try testing.expect(spatializer.room_runs > 0);
    try testing.expect(ears.left > 0);
    try testing.expect(ears.right > 0);
}

test "a voice's effects run between it and its channel, whichever spatializer gives them" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var spatializer: RightEarOnly = .{};
    var mixer = try spatializer.mixer(&game);
    defer mixer.deinit();

    mixer.play(1, "/tone", .{ .channel = .music, .emitter = .{ .position = .{ .x = 0, .y = 0, .z = 1 } } });
    mixer.setVolumes(.{ .master = 1, .effects = 1, .music = 0.5, .voice = 1, .ui = 1 });
    mixer.setListener(.{ .position = .{ .x = 0, .y = 0, .z = -1 } });
    try testing.expectEqual(2, spatializer.places);
    const ears = try settledEars(&mixer);
    try testing.expectEqual(0, ears.left);
    try testing.expect(ears.right > 0);

    mixer.stopAll();
    try testing.expectEqual(1, spatializer.released);
}

test "only sounds placed in the world go through an effect node, on either output" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var spatializer: RightEarOnly = .{};
    var mixer = try spatializer.mixer(&game);
    defer mixer.deinit();

    mixer.play(1, "/tone", .{ .loop = true });
    mixer.play(2, "/tone", .{ .loop = true, .emitter = .{ .position = .{ .x = 1, .y = 0, .z = 0 } } });
    try testing.expectEqual(null, mixer.voices.items[0].effects);
    try testing.expect(mixer.voices.items[1].effects != null);

    mixer.setOutputMode(.speakers);
    try testing.expect(mixer.voices.items[1].effects != null);
    mixer.play(3, "/tone", .{ .loop = true, .emitter = .{ .position = .{ .x = 1, .y = 0, .z = 0 } } });
    try testing.expect(mixer.voices.items[2].effects != null);
}

test "only so many critical sounds are placed exactly, and a freed place goes to the next" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var spatializer: RightEarOnly = .{};
    var mixer = try spatializer.mixer(&game);
    defer mixer.deinit();

    const options: PlayOptions = .{ .loop = true, .priority = .critical, .emitter = .{ .position = .{ .x = 1, .y = 0, .z = 0 } } };
    for (0..precise_voices_max + 2) |i| mixer.play(@intCast(i + 1), "/tone", options);
    try testing.expectEqual(precise_voices_max, mixer.preciseVoices());

    mixer.destroyVoice(&mixer.voices.items[0]);
    _ = mixer.voices.swapRemove(0);
    try testing.expectEqual(precise_voices_max - 1, mixer.preciseVoices());
    mixer.play(100, "/tone", options);
    try testing.expectEqual(precise_voices_max, mixer.preciseVoices());
}

test "a sound comes back out of silence through the spatializer" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var spatializer: RightEarOnly = .{};
    var mixer = try spatializer.mixer(&game);
    defer mixer.deinit();

    const emitter: Emitter = .{ .position = .{ .x = 1, .y = 0, .z = 0 } };
    for (0..voices_max) |i| mixer.play(@intCast(i + 1), "/tone", .{ .loop = true, .emitter = emitter });
    mixer.play(1000, "/tone", .{ .loop = true, .priority = .high, .emitter = emitter });
    try testing.expectEqual(1, mixer.virtual.items.len);
    const silenced = mixer.virtual.items[0].id;

    mixer.destroyVoice(&mixer.voices.items[1]);
    _ = mixer.voices.swapRemove(1);
    var out: [960]f32 = undefined;
    for (0..4) |_| try mixer.mix(&out);
    mixer.updateVoices();
    try testing.expect(hasVoice(&mixer, silenced));
    for (mixer.voices.items) |voice| try testing.expect(voice.spatial != null);
}
