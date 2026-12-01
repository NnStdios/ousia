//! Steam Audio as the `Spatializer`: nothing outside this layer sees it.
//! Built without its optional proprietary parts.

const std = @import("std");
const core = @import("core");
const audio = @import("audio");
const phonon = @import("phonon");
const SteamAudioRoom = @import("SteamAudioRoom.zig");
const SteamAudioSimulation = @import("SteamAudioSimulation.zig");
const SteamAudioVoice = @import("SteamAudioVoice.zig");

const AcousticGeometry = core.AcousticGeometry;
const Listener = audio.Listener;
const Spatializer = audio.Spatializer;
const VoiceEffect = audio.VoiceEffect;
const log = core.log;

/// Heap-allocated so voices and the loader thread can point back at it. Call
/// everything from one thread, the audio worker. Free with `destroy`, once every
/// voice is released.
const SteamAudio = @This();

pub const Error = std.mem.Allocator.Error || SteamAudioVoice.Error;

const occlusion_rate_hz_default = 60;

const sample_rate = 48000;

/// Bytes of a SOFA file, or null for the built-in HRTF.
const HrtfSource = ?[]u8;

gpa: std.mem.Allocator,
io: std.Io,
context: phonon.IPLContext,
audio_settings: phonon.IPLAudioSettings,
hrtf: phonon.IPLHRTF,
/// Released voices on the current HRTF, ready to reuse.
spare: std.ArrayList(*SteamAudioVoice) = .empty,
/// Building an HRTF from a SOFA file takes up to about a second, and no sound
/// should wait for it, so one runs here at a time.
loader: ?std.Thread = null,
/// Set by the loader as it finishes.
loader_done: std.atomic.Value(bool) = .init(false),
loader_source: HrtfSource = null,
loader_result: phonon.IPLHRTF = null,
/// The newest request made while the loader was busy.
next_source: ?HrtfSource = null,
/// What covers sounds; null with no geometry.
simulation: ?*SteamAudioSimulation = null,
occlusion_enabled: bool = true,
occlusion_rate_hz: u32 = occlusion_rate_hz_default,
reflections: Spatializer.Reflections = .{},
/// The reverb every voice sends to; null until `room` is first asked for one.
current_room: ?*SteamAudioRoom = null,

const vtable: Spatializer.VTable = .{
    .destroy = destroySpatializer,
    .acquire = acquire,
    .release = release,
    .useHrtf = useHrtf,
    .hrtfChanged = hrtfChanged,
    .setGeometry = setGeometry,
    .setListener = setListener,
    .setBodyPose = setBodyPose,
    .setOcclusion = setOcclusion,
    .setReflections = setReflections,
    .room = room,
    .logStats = logStats,
};

/// Starts Steam Audio with the built-in HRTF, for mix blocks of `frame_size`
/// frames. `io` must be usable from any thread.
pub fn create(gpa: std.mem.Allocator, io: std.Io, frame_size: u32) Error!*SteamAudio {
    const steam_audio = try gpa.create(SteamAudio);
    errdefer gpa.destroy(steam_audio);
    var context_settings: phonon.IPLContextSettings = .{
        .version = phonon.STEAMAUDIO_VERSION,
        .logCallback = logMessage,
        .simdLevel = phonon.IPL_SIMDLEVEL_AVX2,
    };
    var context: phonon.IPLContext = null;
    if (phonon.iplContextCreate(&context_settings, &context) != phonon.IPL_STATUS_SUCCESS) return error.SteamAudioFailed;
    errdefer phonon.iplContextRelease(&context);
    const audio_settings: phonon.IPLAudioSettings = .{ .samplingRate = sample_rate, .frameSize = @intCast(frame_size) };
    steam_audio.* = .{
        .gpa = gpa,
        .io = io,
        .context = context,
        .audio_settings = audio_settings,
        .hrtf = createHrtf(context, audio_settings, null) orelse return error.SteamAudioFailed,
    };
    return steam_audio;
}

pub fn destroy(steam_audio: *SteamAudio) void {
    steam_audio.dropRoom();
    if (steam_audio.simulation) |simulation| simulation.destroy();
    if (steam_audio.loader) |loader| {
        loader.join();
        steam_audio.finishLoad();
    }
    if (steam_audio.next_source) |source| freeSource(steam_audio.gpa, source);
    steam_audio.dropSpareVoices();
    steam_audio.spare.deinit(steam_audio.gpa);
    if (steam_audio.loader_result != null) phonon.iplHRTFRelease(&steam_audio.loader_result);
    phonon.iplHRTFRelease(&steam_audio.hrtf);
    phonon.iplContextRelease(&steam_audio.context);
    steam_audio.gpa.destroy(steam_audio);
}

pub fn spatializer(steam_audio: *SteamAudio) Spatializer {
    return .{ .ctx = steam_audio, .vtable = &vtable };
}

/// For `Audio.useSpatializer`.
pub fn createSpatializer(gpa: std.mem.Allocator, io: std.Io, frame_size: u32) Spatializer.Error!Spatializer {
    const steam_audio = create(gpa, io, frame_size) catch return error.SpatializerFailed;
    return steam_audio.spatializer();
}

fn destroySpatializer(ctx: *anyopaque) void {
    of(ctx).destroy();
}

fn of(ctx: *anyopaque) *SteamAudio {
    return @ptrCast(@alignCast(ctx));
}

fn acquire(ctx: *anyopaque) Spatializer.Error!Spatializer.Voice {
    const steam_audio = of(ctx);
    const voice = steam_audio.spare.pop() orelse steam_audio.createVoice() catch return error.SpatializerFailed;
    if (steam_audio.simulation) |simulation| voice.attach(simulation);
    return .{ .ctx = voice, .effect = voice.effect(), .place = placeVoice, .settle = settleVoice };
}

fn createVoice(steam_audio: *SteamAudio) Error!*SteamAudioVoice {
    const voice = try steam_audio.gpa.create(SteamAudioVoice);
    errdefer steam_audio.gpa.destroy(voice);
    try voice.init(steam_audio.context, steam_audio.hrtf, steam_audio.audio_settings);
    return voice;
}

fn placeVoice(ctx: *anyopaque, placement: Spatializer.Placement) void {
    const voice: *SteamAudioVoice = @ptrCast(@alignCast(ctx));
    voice.place(placement);
}

fn settleVoice(ctx: *anyopaque) void {
    const voice: *SteamAudioVoice = @ptrCast(@alignCast(ctx));
    voice.settle();
}

fn release(ctx: *anyopaque, handle: Spatializer.Voice) void {
    const steam_audio = of(ctx);
    const voice: *SteamAudioVoice = @ptrCast(@alignCast(handle.ctx));
    voice.detach();
    if (voice.hrtf == steam_audio.hrtf) {
        voice.reset();
        if (steam_audio.spare.append(steam_audio.gpa, voice)) return else |_| {}
    }
    voice.deinit();
    steam_audio.gpa.destroy(voice);
}

fn useHrtf(ctx: *anyopaque, sofa: ?[]const u8) void {
    const steam_audio = of(ctx);
    const source: HrtfSource = if (sofa) |bytes| steam_audio.gpa.dupe(u8, bytes) catch {
        log.warn(.audio, "out of memory reading an HRTF", .{});
        return;
    } else null;
    if (steam_audio.loader != null) {
        if (steam_audio.next_source) |dropped| freeSource(steam_audio.gpa, dropped);
        steam_audio.next_source = source;
        return;
    }
    steam_audio.startLoad(source);
}

fn startLoad(steam_audio: *SteamAudio, source: HrtfSource) void {
    steam_audio.loader_source = source;
    steam_audio.loader_done.store(false, .monotonic);
    steam_audio.loader = std.Thread.spawn(.{}, loadHrtf, .{steam_audio}) catch |err| {
        log.warn(.audio, "cannot load an HRTF: {t}", .{err});
        freeSource(steam_audio.gpa, source);
        steam_audio.loader_source = null;
        return;
    };
}

fn loadHrtf(steam_audio: *SteamAudio) void {
    steam_audio.loader_result = createHrtf(steam_audio.context, steam_audio.audio_settings, steam_audio.loader_source);
    steam_audio.loader_done.store(true, .release);
}

/// Joined-up loader cleanup; `loader_result` stays for the caller to take.
fn finishLoad(steam_audio: *SteamAudio) void {
    steam_audio.loader = null;
    freeSource(steam_audio.gpa, steam_audio.loader_source);
    steam_audio.loader_source = null;
}

fn hrtfChanged(ctx: *anyopaque) bool {
    const steam_audio = of(ctx);
    const loader = steam_audio.loader orelse return false;
    if (!steam_audio.loader_done.load(.acquire)) return false;
    loader.join();
    steam_audio.finishLoad();
    var loaded = steam_audio.loader_result;
    steam_audio.loader_result = null;
    if (steam_audio.next_source) |source| {
        steam_audio.next_source = null;
        if (loaded != null) phonon.iplHRTFRelease(&loaded);
        steam_audio.startLoad(source);
        return false;
    }
    if (loaded == null) return false;
    phonon.iplHRTFRelease(&steam_audio.hrtf);
    steam_audio.hrtf = loaded;
    steam_audio.dropSpareVoices();
    return true;
}

fn setGeometry(ctx: *anyopaque, geometry: ?*const AcousticGeometry, acoustics: ?core.acoustics_format.Acoustics) void {
    const steam_audio = of(ctx);
    steam_audio.dropRoom();
    if (steam_audio.simulation) |simulation| simulation.destroy();
    steam_audio.simulation = null;
    const new_geometry = geometry orelse return;
    const baked: ?[]const u8 = if (acoustics) |file| if (file.header[0].kind == .steam_audio) file.data else null else null;
    const simulation = SteamAudioSimulation.create(steam_audio.gpa, steam_audio.io, steam_audio.context, steam_audio.audio_settings, new_geometry, baked, steam_audio.occlusion_rate_hz) catch |err| {
        log.warn(.audio, "sounds will not be covered by walls: {t}", .{err});
        return;
    };
    simulation.configure(steam_audio.occlusion_enabled, steam_audio.occlusion_rate_hz);
    simulation.configureReflections(steam_audio.reflections);
    steam_audio.simulation = simulation;
}

fn setListener(ctx: *anyopaque, listener: Listener) void {
    const simulation = of(ctx).simulation orelse return;
    simulation.setListener(listener.position, listener.axes());
}

fn setReflections(ctx: *anyopaque, reflections: Spatializer.Reflections) void {
    const steam_audio = of(ctx);
    steam_audio.reflections = reflections;
    if (steam_audio.simulation) |simulation| simulation.configureReflections(reflections);
}

fn room(ctx: *anyopaque) ?VoiceEffect {
    const steam_audio = of(ctx);
    const simulation = steam_audio.simulation orelse return null;
    if (!simulation.hasRoom()) return null;
    if (steam_audio.current_room) |current| {
        if (current.hrtf == steam_audio.hrtf) return current.effect();
        steam_audio.dropRoom();
    }
    const created = steam_audio.createRoom(simulation) catch |err| {
        log.warn(.audio, "no reverb: {t}", .{err});
        return null;
    };
    steam_audio.current_room = created;
    return created.effect();
}

fn createRoom(steam_audio: *SteamAudio, simulation: *SteamAudioSimulation) Error!*SteamAudioRoom {
    const created = try steam_audio.gpa.create(SteamAudioRoom);
    errdefer steam_audio.gpa.destroy(created);
    try created.init(steam_audio.context, steam_audio.hrtf, steam_audio.audio_settings, simulation);
    return created;
}

fn dropRoom(steam_audio: *SteamAudio) void {
    const current = steam_audio.current_room orelse return;
    current.deinit();
    steam_audio.gpa.destroy(current);
    steam_audio.current_room = null;
}

fn setBodyPose(ctx: *anyopaque, index: usize, pose: ?core.math.Pose) void {
    const simulation = of(ctx).simulation orelse return;
    simulation.setBodyPose(index, pose);
}

fn setOcclusion(ctx: *anyopaque, enabled: bool, rate_hz: u32) void {
    const steam_audio = of(ctx);
    steam_audio.occlusion_enabled = enabled;
    steam_audio.occlusion_rate_hz = rate_hz;
    if (steam_audio.simulation) |simulation| simulation.configure(enabled, rate_hz);
}

fn logStats(ctx: *anyopaque) void {
    const simulation = of(ctx).simulation orelse return;
    simulation.logStats();
}

fn dropSpareVoices(steam_audio: *SteamAudio) void {
    for (steam_audio.spare.items) |voice| {
        voice.deinit();
        steam_audio.gpa.destroy(voice);
    }
    steam_audio.spare.clearRetainingCapacity();
}

fn freeSource(gpa: std.mem.Allocator, source: HrtfSource) void {
    if (source) |bytes| gpa.free(bytes);
}

/// Slow; logs and returns null if `source` is no HRTF Steam Audio can use.
fn createHrtf(context: phonon.IPLContext, audio_settings: phonon.IPLAudioSettings, source: HrtfSource) phonon.IPLHRTF {
    var settings = audio_settings;
    var hrtf_settings: phonon.IPLHRTFSettings = .{ .type = phonon.IPL_HRTFTYPE_DEFAULT, .volume = 1, .normType = phonon.IPL_HRTFNORMTYPE_NONE };
    if (source) |bytes| {
        hrtf_settings.type = phonon.IPL_HRTFTYPE_SOFA;
        hrtf_settings.sofaData = bytes.ptr;
        hrtf_settings.sofaDataSize = std.math.cast(c_int, bytes.len) orelse return null;
    }
    var hrtf: phonon.IPLHRTF = null;
    if (phonon.iplHRTFCreate(context, &settings, &hrtf_settings, &hrtf) != phonon.IPL_STATUS_SUCCESS) {
        log.warn(.audio, "cannot use that HRTF", .{});
        return null;
    }
    return hrtf;
}

fn logMessage(level: phonon.IPLLogLevel, message: [*c]const u8) callconv(.c) void {
    const text = std.mem.trimEnd(u8, std.mem.span(message), "\r\n");
    switch (level) {
        phonon.IPL_LOGLEVEL_ERROR, phonon.IPL_LOGLEVEL_WARNING => log.warn(.audio, "steam audio: {s}", .{text}),
        else => log.debug(.audio, "steam audio: {s}", .{text}),
    }
}

const testing = std.testing;
const test_frames = 128;
const test_blocks = 200;

const EarLevels = struct {
    left: f32,
    right: f32,
    /// A plain difference filter's output: mostly what lies above a few kHz.
    left_treble: f32,
    right_treble: f32,

    fn treble(levels: EarLevels) f32 {
        return levels.left_treble / levels.left + levels.right_treble / levels.right;
    }
};

/// How noise from `direction` reaches each ear, past the first block.
fn hear(steam_audio: *SteamAudio, direction: core.math.Vec3) !EarLevels {
    const handle = try acquire(steam_audio);
    defer release(steam_audio, handle);
    handle.place(handle.ctx, .{ .direction = direction, .distance = 1, .gain = 1, .precise = true, .panned = false, .position = .zero, .attenuation = .{}, .centre_radius = 0.5 });
    var random: std.Random.DefaultPrng = .init(1);
    var sums: [4]f32 = @splat(0);
    var last: [2]f32 = @splat(0);
    for (0..test_blocks) |block| {
        var frames: [test_frames * 2]f32 = undefined;
        for (0..test_frames) |frame| {
            const sample = random.random().floatNorm(f32) * 0.1;
            frames[frame * 2] = sample;
            frames[frame * 2 + 1] = sample;
        }
        handle.effect.process(handle.effect.ctx, &frames, frames[0..0]);
        if (block == 0) continue;
        for (0..test_frames) |frame| {
            for (0..2) |ear| {
                const sample = frames[frame * 2 + ear];
                sums[ear] += sample * sample;
                sums[ear + 2] += (sample - last[ear]) * (sample - last[ear]);
                last[ear] = sample;
            }
        }
    }
    return .{ .left = @sqrt(sums[0]), .right = @sqrt(sums[1]), .left_treble = @sqrt(sums[2]), .right_treble = @sqrt(sums[3]) };
}

test "the ears hear front from back, above from below, and left from right" {
    const steam_audio: *SteamAudio = try .create(testing.allocator, testing.io, test_frames);
    defer steam_audio.destroy();

    const right = try hear(steam_audio, .{ .x = 1, .y = 0, .z = 0 });
    try testing.expect(right.right > right.left * 2);
    const left = try hear(steam_audio, .{ .x = -1, .y = 0, .z = 0 });
    try testing.expect(left.left > left.right * 2);

    const ahead = try hear(steam_audio, .{ .x = 0, .y = 0, .z = 1 });
    const behind = try hear(steam_audio, .{ .x = 0, .y = 0, .z = -1 });
    try testing.expect(ahead.treble() > behind.treble() * 1.1);

    const above = try hear(steam_audio, .{ .x = 0, .y = 1, .z = 0 });
    const below = try hear(steam_audio, .{ .x = 0, .y = -1, .z = 0 });
    try testing.expect(@abs(above.treble() / below.treble() - 1) > 0.1);
}

const sweep_step = 0.01;
const sweep_steps = 300;
/// Moving one `sweep_step` must not change an ear by more than this share of the louder one.
const sweep_step_max = 0.05;

/// The largest change in either ear between neighbouring spots, as a ratio of
/// the louder one, walking a listener along `axis` past a sound `offset` away.
fn sweepPast(steam_audio: *SteamAudio, axis: core.math.Vec3, offset: core.math.Vec3, panned: bool, precise: bool) !f32 {
    const handle = try acquire(steam_audio);
    defer release(steam_audio, handle);
    var worst: f32 = 0;
    var previous: ?[2]f32 = null;
    for (0..sweep_steps + 1) |step| {
        const along = (@as(f32, @floatFromInt(step)) - sweep_steps / 2) * sweep_step;
        const towards = axis.scale(along).add(offset);
        const distance = towards.length();
        const direction = if (distance > 0) towards.normalized() else axis;
        handle.place(handle.ctx, .{ .direction = direction, .distance = distance, .gain = 1, .precise = precise, .panned = panned, .position = .zero, .attenuation = .{}, .centre_radius = 0.5 });
        // The same noise at every spot, so only the placement changes the levels.
        var random: std.Random.DefaultPrng = .init(1);
        var sums: [2]f32 = @splat(0);
        for (0..test_blocks) |block| {
            var frames: [test_frames * 2]f32 = undefined;
            for (0..test_frames) |frame| {
                const sample = random.random().floatNorm(f32) * 0.1;
                frames[frame * 2] = sample;
                frames[frame * 2 + 1] = sample;
            }
            handle.effect.process(handle.effect.ctx, &frames, frames[0..0]);
            if (block == 0) continue;
            for (0..test_frames) |frame| {
                sums[0] += frames[frame * 2] * frames[frame * 2];
                sums[1] += frames[frame * 2 + 1] * frames[frame * 2 + 1];
            }
        }
        const levels: [2]f32 = .{ @sqrt(sums[0]), @sqrt(sums[1]) };
        if (previous) |last| {
            const louder = @max(levels[0], levels[1]);
            for (levels, last) |now, then| worst = @max(worst, @abs(now - then) / louder);
        }
        previous = levels;
    }
    return worst;
}

test "walking through a sound moves both ears a little at a time" {
    const steam_audio: *SteamAudio = try .create(testing.allocator, testing.io, test_frames);
    defer steam_audio.destroy();

    const axes = [_]core.math.Vec3{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 } };
    for (axes) |axis| {
        for ([_]bool{ false, true }) |panned| {
            try testing.expect(try sweepPast(steam_audio, axis, .zero, panned, false) < sweep_step_max);
        }
    }
}

test "walking under a sound does not flip it from one side to the other" {
    const steam_audio: *SteamAudio = try .create(testing.allocator, testing.io, test_frames);
    defer steam_audio.destroy();

    const axis: core.math.Vec3 = .{ .x = 1, .y = 0, .z = 0 };
    const overhead: core.math.Vec3 = .{ .x = 0, .y = 2, .z = 0 };
    try testing.expect(try sweepPast(steam_audio, axis, overhead, true, false) < sweep_step_max);
    try testing.expect(try sweepPast(steam_audio, axis, overhead, false, true) < sweep_step_max);
}

test "a sound's own radius sets how close it centres, and 0 never does" {
    var placement: Spatializer.Placement = .{ .direction = .zero, .distance = 1, .gain = 1, .precise = false, .panned = false, .position = .zero, .attenuation = .{}, .centre_radius = 2 };
    try testing.expectEqual(0.5, placement.spatialAmount());
    placement.distance = 2;
    try testing.expectEqual(1, placement.spatialAmount());
    placement.centre_radius = 0;
    placement.distance = 0;
    try testing.expectEqual(1, placement.spatialAmount());
}

test "in the middle of a sound both ears hear it alike" {
    const steam_audio: *SteamAudio = try .create(testing.allocator, testing.io, test_frames);
    defer steam_audio.destroy();
    const handle = try acquire(steam_audio);
    defer release(steam_audio, handle);

    for ([_]bool{ false, true }) |panned| {
        handle.place(handle.ctx, .{ .direction = .{ .x = 1, .y = 0, .z = 0 }, .distance = 0, .gain = 1, .precise = false, .panned = panned, .position = .zero, .attenuation = .{}, .centre_radius = 0.5 });
        for (0..test_blocks) |_| {
            var frames: [test_frames * 2]f32 = @splat(0.5);
            handle.effect.process(handle.effect.ctx, &frames, frames[0..0]);
            for (0..test_frames) |frame| try testing.expectApproxEqAbs(frames[frame * 2], frames[frame * 2 + 1], 1e-3);
        }
    }
}

test "a released voice starts over, with nothing left of its last sound" {
    const steam_audio: *SteamAudio = try .create(testing.allocator, testing.io, test_frames);
    defer steam_audio.destroy();

    const first = try acquire(steam_audio);
    var frames: [test_frames * 2]f32 = @splat(0.5);
    first.effect.process(first.effect.ctx, &frames, frames[0..0]);
    release(steam_audio, first);

    const second = try acquire(steam_audio);
    defer release(steam_audio, second);
    try testing.expectEqual(first.ctx, second.ctx);
    @memset(&frames, 0);
    second.effect.process(second.effect.ctx, &frames, frames[0..0]);
    for (frames) |sample| try testing.expectApproxEqAbs(0, sample, 1e-6);
}

test "a block of the wrong size passes through untouched" {
    const steam_audio: *SteamAudio = try .create(testing.allocator, testing.io, test_frames);
    defer steam_audio.destroy();
    const voice = try acquire(steam_audio);
    defer release(steam_audio, voice);

    var frames: [test_frames]f32 = @splat(0.5);
    voice.effect.process(voice.effect.ctx, &frames, frames[0..0]);
    for (frames) |sample| try testing.expectEqual(0.5, sample);
}

test "a voice on an old HRTF is freed, not reused, and only the newest request of several counts" {
    const steam_audio: *SteamAudio = try .create(testing.allocator, testing.io, test_frames);
    defer steam_audio.destroy();
    const old = try acquire(steam_audio);

    useHrtf(steam_audio, "not a SOFA file");
    useHrtf(steam_audio, "also not one");
    useHrtf(steam_audio, null);
    var switched = false;
    for (0..1000) |_| {
        switched = hrtfChanged(steam_audio);
        if (switched) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    }
    try testing.expect(switched);

    release(steam_audio, old);
    try testing.expectEqual(0, steam_audio.spare.items.len);
}
