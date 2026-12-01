//! The game's sound: the interface every other layer uses. Nothing here
//! blocks. Calls queue up for one worker thread, which starts the audio
//! device and loads sounds there, so neither ever costs a frame.

const std = @import("std");
const core = @import("core");
const Mixer = @import("Mixer.zig");
const Spatializer = @import("Spatializer.zig");

const AcousticGeometry = core.AcousticGeometry;
const log = core.log;
const Pose = core.math.Pose;

pub const Channel = Mixer.Channel;
pub const Emitter = @import("Emitter.zig");
pub const Listener = @import("Listener.zig");
pub const OutputMode = Mixer.OutputMode;
pub const PlayOptions = Mixer.PlayOptions;
pub const Volumes = Mixer.Volumes;
pub const Dynamics = Mixer.Dynamics;
pub const Priority = Mixer.Priority;
pub const VoiceId = Mixer.VoiceId;
pub const NativeOutput = @import("NativeOutput.zig");

/// Call from one thread (the main thread). Free with `deinit`, before
/// anything mounted in `vfs` goes away.
pub const Audio = @This();

/// Calls waiting at once; a call past this is dropped (logged). Far past any
/// frame's worth, unless the worker is busy decoding.
const commands_max = 256;
const voice_update_interval_ns = 50 * std.time.ns_per_ms;
/// Voices moved at once between worker wakeups; a move past this is dropped.
/// The next frame's move replaces it, so none is lost for long.
const moves_max = Mixer.voices_max * 2;

/// Which way `audio_play_orbit` circles the listener.
const OrbitPlane = enum {
    /// Around the ears, at ear height: ahead, left, behind, right.
    horizontal,
    /// Up and over: ahead, above, behind, below.
    vertical,
};

const occlusion_rate_hz_default = 60;

/// How far `audio_play_orbit` circles from the listener, metres.
const orbit_radius = 4;
/// How long `audio_play_orbit` takes to circle once, seconds.
const orbit_period = 4;

const Move = struct { id: VoiceId, emitter: Emitter };
const BodyMove = struct { index: usize, pose: ?Pose };
const Occlusion = struct { enabled: bool, rate_hz: u32 };
const MapGeometry = struct { geometry: *AcousticGeometry, acoustics_path: ?[]u8 };

/// One body of the map: the newest pose from `setBodyPose`, kept here so only
/// a real change wakes the worker.
const Body = struct { pose: ?Pose, moved: bool = false };

const Command = union(enum) {
    play: struct { id: VoiceId, path: []u8, options: PlayOptions },
    preload: []u8,
    stop_all,
    reload_sounds,
    volumes: Volumes,
    dynamics: Dynamics,
    listener: Listener,
    output_mode: OutputMode,
    /// Empty for the built-in one.
    hrtf: []u8,
    geometry: MapGeometry,
    body_pose: BodyMove,
    occlusion: Occlusion,
    reflections: Spatializer.Reflections,
    move: Move,
    voice_volume: struct { id: VoiceId, volume: f32 },
    voice_pitch: struct { id: VoiceId, pitch: f32 },
    log_stats,
    update_voices,
    quit,

    fn deinit(command: Command, gpa: std.mem.Allocator) void {
        switch (command) {
            .play => |play_command| gpa.free(play_command.path),
            .preload, .hrtf => |path| gpa.free(path),
            .geometry => |map| {
                map.geometry.destroy();
                if (map.acoustics_path) |path| gpa.free(path);
            },
            .stop_all, .reload_sounds, .volumes, .dynamics, .listener, .output_mode, .body_pose, .occlusion, .reflections, .move, .voice_volume, .voice_pitch, .log_stats, .update_voices, .quit => {},
        }
    }
};

gpa: std.mem.Allocator,
io: std.Io,
vfs: *core.Vfs,
worker: ?std.Thread = null,
/// Guards `commands`, which the main thread appends to and the worker drains.
mutex: std.Io.Mutex = .init,
commands_ready: std.Io.Condition = .init,
commands: std.ArrayList(Command) = .empty,
/// Set by `watchCvars`.
cvars: ?*const core.CvarRegistry = null,
/// What the cvars last asked for.
volumes: Volumes = .{},
dynamics: Dynamics = .{},
/// Set by `useNativeOutput`.
native_output: ?NativeOutput = null,
/// Set by `useSpatializer`.
create_spatializer: ?Spatializer.Create = null,
/// When the worker last reviewed which sounds are heard.
voices_updated: ?std.Io.Timestamp = null,
/// `audio_hrtf` has named a file at least once, so emptying it means going back.
hrtf_chosen: bool = false,
/// Taken from `audio_period_frames` by `start`.
period_frames: u32 = Mixer.default_period_frames,
/// The last id `play` handed out.
last_voice_id: VoiceId = 0,
/// The sound `audio_play_orbit` keeps moving.
orbit: ?struct { id: VoiceId, started: std.Io.Timestamp, plane: OrbitPlane } = null,
/// Where `setListener` last put the ears; written under `mutex`.
listener: Listener = .{},
/// `listener` has moved since the worker last took it.
listener_moved: bool = false,
/// The worker should review which sounds are heard.
voices_due: bool = false,
/// Newest position per voice, under `mutex`, so a slow load cannot build up
/// a backlog of old ones.
moves: [moves_max]Move = undefined,
moves_len: usize = 0,
/// One per body of the map last given to `setMap`, under `mutex`.
bodies: []Body = &.{},
/// Some of `bodies` have moved since the worker last looked.
bodies_moved: bool = false,
/// The id of the last play the worker took; moves wait until theirs is taken.
played_id: VoiceId = 0,

/// Silent until `start`; calls made before then wait for it. `gpa` must be
/// thread-safe and `io` usable from the worker thread.
pub fn init(gpa: std.mem.Allocator, io: std.Io, vfs: *core.Vfs) Audio {
    return .{ .gpa = gpa, .io = io, .vfs = vfs };
}

/// Stops the worker after its current load, then the sound with it.
pub fn deinit(audio: *Audio) void {
    if (audio.worker) |worker| {
        audio.push(.quit, .always);
        worker.join();
    }
    for (audio.commands.items) |command| command.deinit(audio.gpa);
    audio.commands.deinit(audio.gpa);
    audio.gpa.free(audio.bodies);
}

/// Sends finished sound through `output`, falling back to miniaudio's device
/// when it fails to open. Call before `start`.
pub fn useNativeOutput(audio: *Audio, output: NativeOutput) void {
    audio.native_output = output;
}

/// Places sounds with what `create` makes, falling back to panning when it
/// fails. Call before `start`.
pub fn useSpatializer(audio: *Audio, create: Spatializer.Create) void {
    audio.create_spatializer = create;
}

/// Starts the worker; `audio` must not move until `deinit`. Call at most once.
pub fn start(audio: *Audio) std.Thread.SpawnError!void {
    if (audio.cvars) |cvars| audio.period_frames = @intCast((cvars.get("audio_period_frames") orelse unreachable).value.integer); // registered by registerCvars
    audio.worker = try std.Thread.spawn(.{}, run, .{audio});
}

/// Plays the sound at absolute VFS `path`, given without its extension so
/// any format serves. Loads it first if `preload` has not. Missing sounds log.
/// Returns at once with the id to pass `moveVoice`.
pub fn play(audio: *Audio, path: []const u8, options: PlayOptions) VoiceId {
    audio.last_voice_id += 1;
    const id = audio.last_voice_id;
    const copy = audio.gpa.dupe(u8, path) catch {
        logOutOfMemory();
        return id;
    };
    audio.push(.{ .play = .{ .id = id, .path = copy, .options = options } }, .unless_full);
    return id;
}

/// Moves a playing sound. Call as often as it moves; only the newest position
/// counts. Ignored once the sound has ended or been replaced.
pub fn moveVoice(audio: *Audio, id: VoiceId, emitter: Emitter) void {
    audio.mutex.lockUncancelable(audio.io);
    defer audio.mutex.unlock(audio.io);
    for (audio.moves[0..audio.moves_len]) |*move| {
        if (move.id == id) {
            move.emitter = emitter;
            return;
        }
    }
    if (audio.moves_len == moves_max) return;
    audio.moves[audio.moves_len] = .{ .id = id, .emitter = emitter };
    audio.moves_len += 1;
    audio.commands_ready.signal(audio.io);
}

/// Loads the sound at `path` ahead of time, so playing it later starts at once.
pub fn preload(audio: *Audio, path: []const u8) void {
    const copy = audio.gpa.dupe(u8, path) catch return logOutOfMemory();
    audio.push(.{ .preload = copy }, .unless_full);
}

/// Changes a playing sound's own volume, linear. Ignored once it has ended.
pub fn setVoiceVolume(audio: *Audio, id: VoiceId, volume: f32) void {
    audio.push(.{ .voice_volume = .{ .id = id, .volume = volume } }, .unless_full);
}

/// Changes a playing sound's pitch. Ignored once it has ended, and for one
/// that started at a pitch of 1 without `PlayOptions.pitch_varies`.
pub fn setVoicePitch(audio: *Audio, id: VoiceId, pitch: f32) void {
    audio.push(.{ .voice_pitch = .{ .id = id, .pitch = pitch } }, .unless_full);
}

/// Stops everything playing.
pub fn stopAll(audio: *Audio) void {
    audio.orbit = null;
    audio.push(.stop_all, .unless_full);
}

/// Stops everything playing and forgets the sounds loaded so far, so a mount
/// that replaces one takes effect. Call after mounting; the next `play` or
/// `preload` of each reads it again.
pub fn reloadSounds(audio: *Audio) void {
    audio.orbit = null;
    audio.push(.reload_sounds, .always);
}

/// Moves the ears, for every sound from now on and those already playing.
/// Call once a frame; the worker only ever takes the newest, ahead of any
/// queued call, so a slow load cannot build up a backlog of old positions.
pub fn setListener(audio: *Audio, listener: Listener) void {
    audio.moveOrbit(listener);
    audio.requestVoiceUpdate();
    if (std.meta.eql(listener, audio.listener)) return;
    audio.mutex.lockUncancelable(audio.io);
    defer audio.mutex.unlock(audio.io);
    audio.listener = listener;
    audio.listener_moved = true;
    audio.commands_ready.signal(audio.io);
}

/// Gives sound the map to be blocked by, replacing any before it, with each
/// mover as a body. `acoustics_path` names its baked sound in the VFS, if it
/// may have any. Both are only read during the call; the slow part happens on
/// the worker.
pub fn setMap(audio: *Audio, map: core.map_format.Map, acoustics_path: ?[]const u8) void {
    const geometry: *AcousticGeometry = AcousticGeometry.create(audio.gpa, map) catch return logOutOfMemory();
    const owned_path = if (acoustics_path) |path| audio.gpa.dupe(u8, path) catch {
        geometry.destroy();
        return logOutOfMemory();
    } else null;
    const bodies = audio.gpa.alloc(Body, geometry.bodies.len) catch {
        geometry.destroy();
        if (owned_path) |path| audio.gpa.free(path);
        return logOutOfMemory();
    };
    for (bodies, geometry.body_poses) |*body, pose| body.* = .{ .pose = pose };
    audio.mutex.lockUncancelable(audio.io);
    const old_bodies = audio.bodies;
    audio.bodies = bodies;
    audio.bodies_moved = false;
    audio.mutex.unlock(audio.io);
    audio.gpa.free(old_bodies);
    audio.push(.{ .geometry = .{ .geometry = geometry, .acoustics_path = owned_path } }, .always);
}

/// Moves a mover for sound, or takes it away if `pose` is null. Call as often
/// as you like: only a change reaches the worker, and then only the newest.
pub fn setBodyPose(audio: *Audio, index: usize, pose: ?Pose) void {
    audio.mutex.lockUncancelable(audio.io);
    defer audio.mutex.unlock(audio.io);
    if (index >= audio.bodies.len) return;
    const body = &audio.bodies[index];
    if (std.meta.eql(body.pose, pose)) return;
    body.pose = pose;
    body.moved = true;
    audio.bodies_moved = true;
    audio.commands_ready.signal(audio.io);
}

/// Runs off the frame loop, as the worker sleeps until told otherwise.
fn requestVoiceUpdate(audio: *Audio) void {
    const now = std.Io.Timestamp.now(audio.io, .awake);
    const last = audio.voices_updated orelse now;
    if (audio.voices_updated == null) audio.voices_updated = now;
    if (last.durationTo(now).toNanoseconds() < voice_update_interval_ns) return;
    audio.voices_updated = now;
    audio.mutex.lockUncancelable(audio.io);
    defer audio.mutex.unlock(audio.io);
    audio.voices_due = true;
    audio.commands_ready.signal(audio.io);
}

fn moveOrbit(audio: *Audio, listener: Listener) void {
    const orbit = audio.orbit orelse return;
    const seconds: f32 = @floatCast(@as(f64, @floatFromInt(orbit.started.durationTo(std.Io.Timestamp.now(audio.io, .awake)).toNanoseconds())) / 1e9);
    const angle = seconds * std.math.tau / orbit_period;
    const offset: core.math.Vec3 = switch (orbit.plane) {
        .horizontal => .{ .x = @cos(angle), .y = 0, .z = @sin(angle) },
        .vertical => .{ .x = 0, .y = @sin(angle), .z = @cos(angle) },
    };
    audio.moveVoice(orbit.id, .{ .position = listener.position.add(offset.scale(orbit_radius)) });
}

/// Registers the sound cvars; follow them with `watchCvars`.
pub fn registerCvars(cvars: *core.CvarRegistry) core.CvarRegistry.Error!void {
    const volumes = [_]struct { name: []const u8, description: []const u8 }{
        .{ .name = "audio_volume", .description = "Volume of everything, 0 to 1" },
        .{ .name = "audio_volume_effects", .description = "Volume of sound effects, 0 to 1, before audio_volume" },
        .{ .name = "audio_volume_music", .description = "Volume of music, 0 to 1, before audio_volume" },
        .{ .name = "audio_volume_voice", .description = "Volume of speech, 0 to 1, before audio_volume" },
        .{ .name = "audio_volume_ui", .description = "Volume of menu sounds, 0 to 1, before audio_volume" },
    };
    for (volumes) |volume| {
        _ = try cvars.register(.{
            .name = volume.name,
            .description = volume.description,
            .flags = .initOne(.client),
            .default = .{ .floating = 1 },
            .min = 0,
            .max = 1,
            .step = 0.05,
        });
    }
    _ = try cvars.register(.{
        .name = "audio_limiter",
        .description = "Catch peaks before they clip, adding 1 ms of delay",
        .flags = .initOne(.client),
        .default = .{ .boolean = false },
    });
    _ = try cvars.register(.{
        .name = "audio_limiter_ceiling",
        .description = "Highest level audio_limiter lets through, 0 to 1",
        .flags = .initOne(.client),
        .default = .{ .floating = Dynamics.limiter_ceiling_default },
        .min = 0.1,
        .max = 1,
        .step = 0.01,
    });
    _ = try cvars.register(.{
        .name = "audio_ducking_depth",
        .description = "How far music and effects turn down for louder sounds, 0 (off) to 1 (silent)",
        .flags = .initOne(.client),
        .default = .{ .floating = Dynamics.ducking_depth_default },
        .min = 0,
        .max = 1,
        .step = 0.05,
    });
    _ = try cvars.register(.{
        .name = "audio_output_mode",
        .description = "What you listen on: headphones place sounds all around you, speakers only pan them",
        .flags = .initOne(.client),
        .default = .{ .integer = @backingInt(OutputMode.headphones) },
        .min = 0,
        .max = 1,
        .choices = &.{ "headphones", "speakers" },
    });
    _ = try cvars.register(.{
        .name = "audio_hrtf",
        .description = "SOFA file shaping sound for your ears, path without extension; empty for the built-in one",
        .flags = .initOne(.client),
        .default = .{ .string = "" },
    });
    _ = try cvars.register(.{
        .name = "audio_occlusion",
        .description = "Walls and doors muffle and block sounds behind them",
        .flags = .initOne(.client),
        .default = .{ .boolean = true },
    });
    _ = try cvars.register(.{
        .name = "audio_occlusion_rate_hz",
        .description = "How often sounds check what covers them, per second; higher costs CPU, not the audio thread",
        .flags = .initOne(.client),
        .default = .{ .integer = occlusion_rate_hz_default },
        .min = 15,
        .max = 240,
        .step = 15,
    });
    _ = try cvars.register(.{
        .name = "audio_reverb",
        .description = "Rooms ring with the sounds in them, each by its size and materials",
        .flags = .initOne(.client),
        .default = .{ .boolean = true },
    });
    _ = try cvars.register(.{
        .name = "audio_reverb_volume",
        .description = "How loud a room rings, 0 to 1",
        .flags = .initOne(.client),
        .default = .{ .floating = 1 },
        .min = 0,
        .max = 1,
        .step = 0.05,
    });
    _ = try cvars.register(.{
        .name = "audio_reverb_covered_share",
        .description = "How much a sound behind a wall still rings your room, 0 to 1 of the same sound in the open",
        .flags = .initOne(.client),
        .default = .{ .floating = 0.25 },
        .min = 0,
        .max = 1,
        .step = 0.05,
    });
    _ = try cvars.register(.{
        .name = "audio_pathing",
        .description = "Sounds behind walls arrive from the doorway they came through",
        .flags = .initOne(.client),
        .default = .{ .boolean = true },
    });
    _ = try cvars.register(.{
        .name = "audio_period_frames",
        .description = "Frames in each block of audio, lower for less delay; applies on restart",
        .flags = .initOne(.client),
        .default = .{ .integer = Mixer.default_period_frames },
        .min = 64,
        .max = 4096,
        .step = 64,
    });
}

/// Registers the sound commands; `audio` must outlive `commands`.
pub fn registerCommands(audio: *Audio, commands: *core.CommandRegistry) core.CommandRegistry.Error!void {
    try commands.register(.{ .name = "audio_play", .description = "play a sound once: audio_play <path without extension> [pitch]", .handler = cmdPlay, .ctx = audio });
    try commands.register(.{ .name = "audio_play_music", .description = "loop a sound as music, until audio_stop: audio_play_music <path without extension>", .handler = cmdPlayMusic, .ctx = audio });
    try commands.register(.{ .name = "audio_play_here", .description = "loop a sound at the camera's position, until audio_stop: audio_play_here <path without extension> [centre radius in metres]", .handler = cmdPlayHere, .ctx = audio });
    try commands.register(.{ .name = "audio_play_orbit", .description = "loop a sound circling the camera, until audio_stop: audio_play_orbit <path without extension> [vertical]", .handler = cmdPlayOrbit, .ctx = audio });
    try commands.register(.{ .name = "audio_stop", .description = "stop every sound playing", .handler = cmdStop, .ctx = audio });
    try commands.register(.{ .name = "audio_stats", .description = "log block size, voices, and what the mix has cost since the last call", .handler = cmdStats, .ctx = audio });
}

const live_cvars = [_][]const u8{ "audio_volume", "audio_volume_effects", "audio_volume_music", "audio_volume_voice", "audio_volume_ui", "audio_limiter", "audio_limiter_ceiling", "audio_ducking_depth" };

/// Follows the sound cvars from now on; `audio` must outlive `cvars`' last
/// change. Each change queues as it happens, so a sound played after setting
/// a volume is never heard at the old one, not even for its first frame.
pub fn watchCvars(audio: *Audio, cvars: *core.CvarRegistry) core.CvarRegistry.Error!void {
    audio.cvars = cvars;
    for (live_cvars) |name| try cvars.addCallback(name, .{ .ctx = audio, .function = onCvarChanged });
    try cvars.addCallback("audio_output_mode", .{ .ctx = audio, .function = onOutputModeChanged });
    try cvars.addCallback("audio_hrtf", .{ .ctx = audio, .function = onHrtfChanged });
    try cvars.addCallback("audio_occlusion", .{ .ctx = audio, .function = onOcclusionChanged });
    try cvars.addCallback("audio_occlusion_rate_hz", .{ .ctx = audio, .function = onOcclusionChanged });
    try cvars.addCallback("audio_reverb", .{ .ctx = audio, .function = onReflectionsChanged });
    try cvars.addCallback("audio_reverb_volume", .{ .ctx = audio, .function = onReflectionsChanged });
    try cvars.addCallback("audio_reverb_covered_share", .{ .ctx = audio, .function = onReflectionsChanged });
    try cvars.addCallback("audio_pathing", .{ .ctx = audio, .function = onReflectionsChanged });
    audio.syncVolumes(cvars);
    audio.syncDynamics(cvars);
    audio.syncOutputMode(cvars);
    audio.syncHrtf(cvars);
    audio.syncOcclusion(cvars);
    audio.syncReflections(cvars);
}

fn onOutputModeChanged(ctx: ?*anyopaque, _: *const core.Cvar, _: core.Cvar.Value) void {
    const audio = of(ctx);
    audio.syncOutputMode(audio.cvars.?); // `watchCvars` sets it before adding this callback
}

fn onHrtfChanged(ctx: ?*anyopaque, _: *const core.Cvar, _: core.Cvar.Value) void {
    const audio = of(ctx);
    audio.syncHrtf(audio.cvars.?); // `watchCvars` sets it before adding this callback
}

fn onOcclusionChanged(ctx: ?*anyopaque, _: *const core.Cvar, _: core.Cvar.Value) void {
    const audio = of(ctx);
    audio.syncOcclusion(audio.cvars.?); // `watchCvars` sets it before adding this callback
}

fn syncOcclusion(audio: *Audio, cvars: *const core.CvarRegistry) void {
    // Both are registered by registerCvars; the rate's range keeps it positive.
    const enabled = (cvars.get("audio_occlusion") orelse unreachable).value.boolean;
    const rate_hz = (cvars.get("audio_occlusion_rate_hz") orelse unreachable).value.integer;
    audio.push(.{ .occlusion = .{ .enabled = enabled, .rate_hz = @intCast(rate_hz) } }, .always);
}

fn onReflectionsChanged(ctx: ?*anyopaque, _: *const core.Cvar, _: core.Cvar.Value) void {
    const audio = of(ctx);
    audio.syncReflections(audio.cvars.?); // `watchCvars` sets it before adding this callback
}

fn syncReflections(audio: *Audio, cvars: *const core.CvarRegistry) void {
    // All are registered by registerCvars.
    audio.push(.{ .reflections = .{
        .reverb = (cvars.get("audio_reverb") orelse unreachable).value.boolean,
        .reverb_volume = @floatCast((cvars.get("audio_reverb_volume") orelse unreachable).value.floating),
        .reverb_covered_share = @floatCast((cvars.get("audio_reverb_covered_share") orelse unreachable).value.floating),
        .pathing = (cvars.get("audio_pathing") orelse unreachable).value.boolean,
    } }, .always);
}

fn syncOutputMode(audio: *Audio, cvars: *const core.CvarRegistry) void {
    const value = (cvars.get("audio_output_mode") orelse unreachable).value.integer; // registered by registerCvars
    audio.push(.{ .output_mode = @fromBackingInt(@intCast(value)) }, .always); // the cvar's range is the enum's
}

fn syncHrtf(audio: *Audio, cvars: *const core.CvarRegistry) void {
    const path = (cvars.get("audio_hrtf") orelse unreachable).value.string; // registered by registerCvars
    if (path.len == 0 and !audio.hrtf_chosen) return; // the built-in one is what starts up
    audio.hrtf_chosen = true;
    const copy = audio.gpa.dupe(u8, path) catch return logOutOfMemory();
    audio.push(.{ .hrtf = copy }, .always);
}

fn onCvarChanged(ctx: ?*anyopaque, _: *const core.Cvar, _: core.Cvar.Value) void {
    const audio = of(ctx);
    const cvars = audio.cvars.?; // `watchCvars` sets it before adding this callback
    audio.syncVolumes(cvars);
    audio.syncDynamics(cvars);
}

fn syncVolumes(audio: *Audio, cvars: *const core.CvarRegistry) void {
    const volumes: Volumes = .{
        .master = volumeCvar(cvars, "audio_volume"),
        .effects = volumeCvar(cvars, "audio_volume_effects"),
        .music = volumeCvar(cvars, "audio_volume_music"),
        .voice = volumeCvar(cvars, "audio_volume_voice"),
        .ui = volumeCvar(cvars, "audio_volume_ui"),
    };
    if (std.meta.eql(volumes, audio.volumes)) return;
    audio.volumes = volumes;
    audio.push(.{ .volumes = volumes }, .unless_full);
}

fn syncDynamics(audio: *Audio, cvars: *const core.CvarRegistry) void {
    const dynamics: Dynamics = .{
        .limiter = (cvars.get("audio_limiter") orelse unreachable).value.boolean, // registered by registerCvars
        .limiter_ceiling = volumeCvar(cvars, "audio_limiter_ceiling"),
        .ducking_depth = volumeCvar(cvars, "audio_ducking_depth"),
    };
    if (std.meta.eql(dynamics, audio.dynamics)) return;
    audio.dynamics = dynamics;
    audio.push(.{ .dynamics = dynamics }, .unless_full);
}

fn volumeCvar(cvars: *const core.CvarRegistry, name: []const u8) f32 {
    const cvar = cvars.get(name) orelse unreachable; // registered by registerCvars
    return @floatCast(cvar.value.floating);
}

fn logOutOfMemory() void {
    log.warn(.audio, "out of memory queueing a sound", .{});
}

const Urgency = enum { unless_full, always };

/// Queues `command`, owning what it holds from here on.
fn push(audio: *Audio, command: Command, urgency: Urgency) void {
    audio.mutex.lockUncancelable(audio.io);
    defer audio.mutex.unlock(audio.io);
    if (urgency == .unless_full and audio.commands.items.len >= commands_max) {
        log.warn(.audio, "too many sound calls waiting, dropping one", .{});
        command.deinit(audio.gpa);
        return;
    }
    audio.commands.append(audio.gpa, command) catch {
        logOutOfMemory();
        command.deinit(audio.gpa);
        return;
    };
    audio.commands_ready.signal(audio.io);
}

fn take(audio: *Audio) Command {
    audio.mutex.lockUncancelable(audio.io);
    defer audio.mutex.unlock(audio.io);
    while (true) {
        if (audio.voices_due) {
            audio.voices_due = false;
            return .update_voices;
        }
        if (audio.listener_moved) {
            audio.listener_moved = false;
            return .{ .listener = audio.listener };
        }
        if (audio.takeMove()) |move| return .{ .move = move };
        if (audio.takeBodyMove()) |move| return .{ .body_pose = move };
        if (audio.commands.items.len > 0) {
            const command = audio.commands.orderedRemove(0);
            if (command == .play) audio.played_id = command.play.id;
            return command;
        }
        audio.commands_ready.waitUncancelable(audio.io, &audio.mutex);
    }
}

/// A move whose play the worker has reached: one that overtook its play would
/// find no voice and be lost, leaving the sound at its old position.
fn takeMove(audio: *Audio) ?Move {
    for (audio.moves[0..audio.moves_len], 0..) |move, i| {
        if (move.id > audio.played_id) continue;
        audio.moves_len -= 1;
        audio.moves[i] = audio.moves[audio.moves_len];
        return move;
    }
    return null;
}

fn takeBodyMove(audio: *Audio) ?BodyMove {
    if (!audio.bodies_moved) return null;
    for (audio.bodies, 0..) |*body, index| {
        if (!body.moved) continue;
        body.moved = false;
        return .{ .index = index, .pose = body.pose };
    }
    audio.bodies_moved = false;
    return null;
}

fn createSpatializer(audio: *Audio) ?Spatializer {
    const create = audio.create_spatializer orelse return null;
    return create(audio.gpa, audio.io, audio.period_frames) catch |err| {
        log.warn(.audio, "panning sounds, as the spatializer cannot start: {t}", .{err});
        return null;
    };
}

fn run(audio: *Audio) void {
    const spatializer = audio.createSpatializer();
    defer if (spatializer) |created| created.vtable.destroy(created.ctx);
    var mixer: ?Mixer = Mixer.init(audio.gpa, audio.vfs, .{
        .native = audio.native_output,
        .period_frames = audio.period_frames,
        .spatializer = spatializer,
    }) catch |err| blk: {
        log.warn(.audio, "no sound: cannot start the audio device: {t}", .{err});
        break :blk null;
    };
    defer if (mixer) |*started| started.deinit();
    while (true) {
        const command = audio.take();
        defer command.deinit(audio.gpa);
        if (command == .quit) return;
        const target = if (mixer) |*started| started else continue;
        switch (command) {
            .play => |play_command| target.play(play_command.id, play_command.path, play_command.options),
            .preload => |path| _ = target.load(path),
            .stop_all => target.stopAll(),
            .reload_sounds => target.reloadSounds(),
            .volumes => |volumes| target.setVolumes(volumes),
            .dynamics => |dynamics| target.setDynamics(dynamics),
            .listener => |listener| target.setListener(listener),
            .output_mode => |mode| target.setOutputMode(mode),
            .hrtf => |path| target.setHrtf(path),
            .geometry => |map| target.setGeometry(map.geometry, map.acoustics_path),
            .body_pose => |move| target.setBodyPose(move.index, move.pose),
            .occlusion => |occlusion| target.setOcclusion(occlusion.enabled, occlusion.rate_hz),
            .reflections => |reflections| target.setReflections(reflections),
            .move => |move| target.moveVoice(move.id, move.emitter),
            .voice_volume => |change| target.setVoiceVolume(change.id, change.volume),
            .voice_pitch => |change| target.setVoicePitch(change.id, change.pitch),
            .log_stats => target.logStats(),
            .update_voices => target.updateVoices(),
            .quit => unreachable, // returned above
        }
    }
}

fn cmdPlay(_: *core.CommandRegistry, ctx: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) core.CommandRegistry.RunError!void {
    if (args.len == 0 or args.len > 2) return out.writeAll("usage: audio_play <path without extension> [pitch]\n");
    const pitch = if (args.len == 2) std.fmt.parseFloat(f32, args[1]) catch return out.writeAll("audio_play: pitch must be a number\n") else 1;
    _ = playArgument(of(ctx), args[0], .{ .pitch = pitch }, out);
}

fn cmdPlayMusic(_: *core.CommandRegistry, ctx: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) core.CommandRegistry.RunError!void {
    if (args.len != 1) return out.writeAll("usage: audio_play_music <path without extension>\n");
    _ = playArgument(of(ctx), args[0], .{ .channel = .music, .loop = true }, out);
}

fn cmdPlayHere(_: *core.CommandRegistry, ctx: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) core.CommandRegistry.RunError!void {
    if (args.len == 0 or args.len > 2) return out.writeAll("usage: audio_play_here <path without extension> [centre radius in metres]\n");
    const audio = of(ctx);
    var emitter: Emitter = .{ .position = audio.listener.position };
    if (args.len == 2) emitter.centre_radius = std.fmt.parseFloat(f32, args[1]) catch return out.writeAll("audio_play_here: centre radius must be a number\n");
    _ = playArgument(audio, args[0], .{ .loop = true, .emitter = emitter }, out);
}

fn cmdPlayOrbit(_: *core.CommandRegistry, ctx: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) core.CommandRegistry.RunError!void {
    const vertical = args.len == 2 and std.mem.eql(u8, args[1], "vertical");
    if (args.len == 0 or args.len > 2 or (args.len == 2 and !vertical)) return out.writeAll("usage: audio_play_orbit <path without extension> [vertical]\n");
    const audio = of(ctx);
    const id = playArgument(audio, args[0], .{ .loop = true, .emitter = .{ .position = audio.listener.position } }, out) orelse return;
    audio.orbit = .{ .id = id, .started = std.Io.Timestamp.now(audio.io, .awake), .plane = if (vertical) .vertical else .horizontal };
}

fn cmdStop(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
    of(ctx).stopAll();
}

fn cmdStats(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
    of(ctx).push(.log_stats, .unless_full);
}

fn of(ctx: ?*anyopaque) *Audio {
    return @ptrCast(@alignCast(ctx.?)); // `registerCommands` always passes it
}

fn playArgument(audio: *Audio, argument: []const u8, options: PlayOptions, out: *std.Io.Writer) ?VoiceId {
    var buffer: [core.vfs_path.max_path_len]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "/{s}", .{std.mem.trimStart(u8, argument, "/")}) catch {
        out.writeAll("that path is too long\n") catch {};
        return null;
    };
    return audio.play(path, options);
}

const testing = std.testing;

test "a volume set before a play reaches the worker first, however soon the play follows" {
    var vfs = core.Vfs.init(testing.allocator);
    defer vfs.deinit();
    var cvars = core.CvarRegistry.init(testing.allocator);
    defer cvars.deinit();
    try registerCvars(&cvars);
    // Never started, so the queue shows what the worker would get, in order.
    var audio = Audio.init(testing.allocator, testing.io, &vfs);
    defer audio.deinit();
    try cvars.setFromString("audio_volume", "0.25");
    try audio.watchCvars(&cvars);
    try cvars.setFromString("audio_volume_music", "0");
    _ = audio.play("/sound", .{});

    try testing.expectEqual(6, audio.commands.items.len);
    try testing.expectEqual(0.25, audio.commands.items[0].volumes.master);
    try testing.expectEqual(0, audio.commands.items[4].volumes.music);
    try testing.expect(audio.commands.items[5] == .play);
}

test "the worker takes only the newest listener, ahead of anything queued" {
    var vfs = core.Vfs.init(testing.allocator);
    defer vfs.deinit();
    var audio = Audio.init(testing.allocator, testing.io, &vfs);
    defer audio.deinit();
    audio.stopAll();
    audio.setListener(.{ .position = .{ .x = 1, .y = 0, .z = 0 } });
    audio.setListener(.{ .position = .{ .x = 2, .y = 0, .z = 0 } });

    try testing.expectEqual(2, audio.take().listener.position.x);
    try testing.expect(audio.take() == .stop_all);
    try testing.expectEqual(0, audio.commands.items.len);
    try testing.expect(!audio.listener_moved);
}

test "a voice keeps only its newest move, ready ahead of queued calls" {
    var vfs = core.Vfs.init(testing.allocator);
    defer vfs.deinit();
    var audio = Audio.init(testing.allocator, testing.io, &vfs);
    defer audio.deinit();
    const id = audio.play("/sound", .{});
    const started = audio.take();
    defer started.deinit(testing.allocator);
    try testing.expect(started == .play);

    audio.stopAll();
    for ([_]f32{ 1, 2, 3 }) |x| audio.moveVoice(id, .{ .position = .{ .x = x, .y = 0, .z = 0 } });
    try testing.expectEqual(3, audio.take().move.emitter.position.x);
    try testing.expect(audio.take() == .stop_all);
}

test "a move never overtakes the play it belongs to" {
    var vfs = core.Vfs.init(testing.allocator);
    defer vfs.deinit();
    var audio = Audio.init(testing.allocator, testing.io, &vfs);
    defer audio.deinit();
    const id = audio.play("/sound", .{});
    audio.moveVoice(id, .{ .position = .{ .x = 1, .y = 0, .z = 0 } });

    const started = audio.take();
    defer started.deinit(testing.allocator);
    try testing.expect(started == .play);
    try testing.expectEqual(1, audio.take().move.emitter.position.x);
}

test "moves past the limit are dropped, and voices already waiting still move" {
    var vfs = core.Vfs.init(testing.allocator);
    defer vfs.deinit();
    var audio = Audio.init(testing.allocator, testing.io, &vfs);
    defer audio.deinit();
    for (0..moves_max + 1) |i| audio.moveVoice(@intCast(i), .{ .position = .zero });
    try testing.expectEqual(moves_max, audio.moves_len);
    audio.moveVoice(0, .{ .position = .{ .x = 9, .y = 0, .z = 0 } });
    try testing.expectEqual(moves_max, audio.moves_len);
    try testing.expectEqual(9, audio.moves[0].emitter.position.x);
}

test "only a change of pose reaches the worker, and only the newest" {
    var audio: Audio = .init(testing.allocator, testing.io, undefined);
    defer audio.deinit();
    audio.setMap(.{
        .movers = &.{.{ .kind = .door, .start = .{ .position = .{ .x = 1, .y = 0, .z = 0 } } }},
    }, null);
    audio.take().deinit(testing.allocator); // the geometry

    audio.setBodyPose(0, .{ .position = .{ .x = 1, .y = 0, .z = 0 } });
    try testing.expect(!audio.bodies_moved);
    audio.setBodyPose(0, .{ .position = .{ .x = 2, .y = 0, .z = 0 } });
    audio.setBodyPose(0, null);
    audio.setBodyPose(7, null);
    const command = audio.take();
    try testing.expectEqual(null, command.body_pose.pose);
    try testing.expectEqual(null, audio.takeBodyMove());
}
