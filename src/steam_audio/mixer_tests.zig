//! Steam Audio through the mixer: what reaches each ear.

const std = @import("std");
const core = @import("core");
const audio = @import("audio");
const SteamAudio = @import("SteamAudio.zig");
const acoustic_test_map = @import("acoustic_test_map");

const AcousticGeometry = core.AcousticGeometry;
const Emitter = audio.Emitter;
const Mixer = audio.Mixer;
const testing = std.testing;

const mix_channels = 2;

const Ears = struct { left: f32, right: f32 };

fn loudest(samples: []const f32) f32 {
    var peak: f32 = 0;
    for (samples) |sample| peak = @max(peak, @abs(sample));
    return peak;
}

const TestGame = struct {
    tmp: testing.TmpDir,
    source: core.Vfs.DirSource,
    vfs: core.Vfs,

    fn init(game: *TestGame) !void {
        game.tmp = testing.tmpDir(.{});
        const io = testing.io;
        try game.tmp.dir.writeFile(io, .{ .sub_path = "tone.flac", .data = @import("test_flac").data });
        game.source = .{ .io = io, .dir = game.tmp.dir };
        game.vfs = .init(testing.allocator);
        try game.vfs.mount("/", game.source.source());
    }

    fn deinit(game: *TestGame) void {
        game.vfs.deinit();
        game.tmp.cleanup();
    }
};

fn startSteamAudio(game: *TestGame) !struct { steam_audio: *SteamAudio, mixer: Mixer } {
    const steam_audio: *SteamAudio = try .create(testing.allocator, testing.io, Mixer.default_period_frames);
    errdefer steam_audio.destroy();
    const mixer: Mixer = try .init(testing.allocator, &game.vfs, .{ .output = .none, .spatializer = steam_audio.spatializer() });
    return .{ .steam_audio = steam_audio, .mixer = mixer };
}

/// Mean level of each ear.
fn rmsPerEar(samples: []const f32) Ears {
    var ears: Ears = .{ .left = 0, .right = 0 };
    for (0..samples.len / mix_channels) |frame| {
        ears.left += samples[frame * mix_channels] * samples[frame * mix_channels];
        ears.right += samples[frame * mix_channels + 1] * samples[frame * mix_channels + 1];
    }
    const frames: f32 = @floatFromInt(samples.len / mix_channels);
    return .{ .left = @sqrt(ears.left / frames), .right = @sqrt(ears.right / frames) };
}

/// Where in `samples` an ear hears the sound start.
fn firstHeard(samples: []const f32, ear: usize) ?usize {
    for (0..samples.len / mix_channels) |frame| {
        if (@abs(samples[frame * mix_channels + ear]) > 1e-3) return frame;
    }
    return null;
}

/// How loud a new sound from `emitter` is in each ear, the same way every time.
fn earsFrom(mixer: *Mixer, id: Mixer.VoiceId, emitter: Emitter) !Ears {
    mixer.play(id, "/tone", .{ .emitter = emitter, .loop = true });
    defer mixer.stopAll();
    var out: [4800]f32 = undefined;
    for (0..2) |_| try mixer.mix(&out);
    return rmsPerEar(&out);
}

test "on headphones a sound is louder in the nearer ear, and the world is left-handed" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var started = try startSteamAudio(&game);
    defer started.steam_audio.destroy();
    defer started.mixer.deinit();

    const to_the_right = try earsFrom(&started.mixer, 1, .{ .position = .{ .x = 3, .y = 0, .z = 0 } });
    try testing.expect(to_the_right.right > to_the_right.left * 1.5);
    const to_the_left = try earsFrom(&started.mixer, 2, .{ .position = .{ .x = -3, .y = 0, .z = 0 } });
    try testing.expect(to_the_left.left > to_the_left.right * 1.5);

    started.mixer.setListener(.{ .forward = .{ .x = 1, .y = 0, .z = 0 } });
    const now_ahead = try earsFrom(&started.mixer, 3, .{ .position = .{ .x = 3, .y = 0, .z = 0 } });
    try testing.expectApproxEqRel(now_ahead.left, now_ahead.right, 0.2);
}

test "on headphones the far ear hears a sound later than the near one" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var started = try startSteamAudio(&game);
    defer started.steam_audio.destroy();
    defer started.mixer.deinit();

    started.mixer.play(1, "/tone", .{ .emitter = .{ .position = .{ .x = 3, .y = 0, .z = 0 } } });
    var out: [2400]f32 = undefined;
    try started.mixer.mix(&out);
    const right_ear = firstHeard(&out, 1) orelse return error.NothingHeard;
    const left_ear = firstHeard(&out, 0) orelse return error.NothingHeard;
    try testing.expect(left_ear > right_ear);
}

test "on headphones a sound fades with distance by its attenuation" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var started = try startSteamAudio(&game);
    defer started.steam_audio.destroy();
    defer started.mixer.deinit();

    const attenuation: Emitter.Attenuation = .{ .distance_min = 1, .distance_max = 11 };
    const near = try earsFrom(&started.mixer, 1, .{ .position = .{ .x = 0, .y = 0, .z = 1 }, .attenuation = attenuation });
    const halfway = try earsFrom(&started.mixer, 2, .{ .position = .{ .x = 0, .y = 0, .z = 6 }, .attenuation = attenuation });
    try testing.expectApproxEqRel(near.left / 2, halfway.left, 0.2);
}

test "on headphones a sound out of range is silent from its very first sample" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var started = try startSteamAudio(&game);
    defer started.steam_audio.destroy();
    defer started.mixer.deinit();

    started.mixer.play(1, "/tone", .{ .emitter = .{ .position = .{ .x = 0, .y = 0, .z = 100 } } });
    var out: [960]f32 = undefined;
    try started.mixer.mix(&out);
    try testing.expectEqual(0, loudest(&out));
}

test "on headphones a sound on top of the listener plays" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var started = try startSteamAudio(&game);
    defer started.steam_audio.destroy();
    defer started.mixer.deinit();

    started.mixer.play(1, "/tone", .{ .loop = true, .emitter = .{ .position = .zero } });
    var out: [4800]f32 = undefined;
    try started.mixer.mix(&out);
    for (out) |sample| try testing.expect(std.math.isFinite(sample));
    try testing.expect(loudest(&out) > 0.01);
}

test "changing the output mode moves playing sounds to the other path, in the same place" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var started = try startSteamAudio(&game);
    defer started.steam_audio.destroy();
    defer started.mixer.deinit();

    started.mixer.play(1, "/tone", .{ .loop = true, .emitter = .{ .position = .{ .x = 3, .y = 0, .z = 0 } } });
    var out: [4800]f32 = undefined;
    try started.mixer.mix(&out);

    started.mixer.setOutputMode(.speakers);
    for (0..2) |_| try started.mixer.mix(&out);
    const panned = rmsPerEar(&out);
    try testing.expect(panned.right > panned.left * 1.5);

    started.mixer.setOutputMode(.headphones);
    for (0..2) |_| try started.mixer.mix(&out);
    const placed = rmsPerEar(&out);
    try testing.expect(placed.right > placed.left * 1.5);
}

/// A wall across X = 2 of one `transmission`, for sounds at X > 2 heard from the origin.
fn wallGeometry(transmission: [3]f32) !*AcousticGeometry {
    return .create(testing.allocator, .{
        .materials = &.{.{ .substance = .{ .sound = .{ .transmission = transmission } } }},
        .collision_vertices = &.{
            .{ .x = 2, .y = -10, .z = -10 }, .{ .x = 2, .y = -10, .z = 10 },
            .{ .x = 2, .y = 10, .z = 10 },   .{ .x = 2, .y = 10, .z = -10 },
        },
        .collision_triangles = &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } },
        .collision_materials = &.{ 0, 0 },
    });
}

/// What each ear hears at `spot`, facing `forward`, once the sound has had
/// time to find its way round, with the world going on at game speed.
fn earsAfterMoving(mixer: *Mixer, spot: core.math.Vec3, forward: core.math.Vec3) !Ears {
    mixer.setListener(.{ .position = spot, .forward = forward });
    var out: [Mixer.default_period_frames * mix_channels * 8]f32 = undefined;
    for (0..4) |_| {
        try mixer.mix(&out);
        try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    }
    // Long enough for several rounds of a looping note that dies away.
    var heard: [Mixer.default_period_frames * mix_channels * 8 * 32]f32 = undefined;
    for (0..32) |round| {
        try mixer.mix(&out);
        @memcpy(heard[round * out.len ..][0..out.len], &out);
    }
    return rmsPerEar(&heard);
}

test "walking behind a wall, what reaches the ears has no cliff, on the way to its end" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const geometry: *AcousticGeometry = try .create(testing.allocator, try acoustic_test_map.create(arena.allocator()));
    defer geometry.destroy();
    var started = try startSteamAudio(&game);
    defer started.steam_audio.destroy();
    defer started.mixer.deinit();
    const mixer = &started.mixer;
    mixer.setGeometry(geometry, null);
    defer mixer.setGeometry(null, null);
    const spawn: core.math.Vec3 = .{ .x = 3, .y = 1.65, .z = -12 };
    const facing_wall: core.math.Vec3 = .{ .x = 0, .y = 0, .z = -1 };
    mixer.setListener(.{ .position = spawn });
    mixer.play(1, "/tone", .{ .loop = true, .emitter = .{ .position = spawn, .attenuation = .{ .distance_max = 64 } } });
    defer mixer.stopAll();

    var last_db: ?f32 = null;
    for (0..24) |step| {
        const x = -2.9 + @as(f32, @floatFromInt(step)) * 0.15;
        const ears = try earsAfterMoving(mixer, .{ .x = x, .y = 1.65, .z = -8.8 }, facing_wall);
        const db = 10 * std.math.log10(@max(ears.left * ears.left + ears.right * ears.right, 1e-12));
        if (last_db) |last| try testing.expect(@abs(db - last) < 4);
        last_db = db;
        // Facing -Z, the end of the wall at +X is to the listener's left.
        try testing.expect(ears.left > ears.right);
    }
}

fn rms(samples: []const f32) f32 {
    const ears = rmsPerEar(samples);
    return @sqrt((ears.left * ears.left + ears.right * ears.right) / 2);
}

/// The first block of a sound behind a wall of `transmission`, and of the same
/// sound with no wall, in the same voice state.
fn firstBlockThrough(mixer: *Mixer, transmission: [3]f32) !f32 {
    const geometry = try wallGeometry(transmission);
    defer geometry.destroy();
    mixer.setGeometry(geometry, null);
    defer mixer.setGeometry(null, null);
    mixer.play(1, "/tone", .{ .loop = true, .emitter = .{ .position = .{ .x = 4, .y = 0, .z = 0 } } });
    defer mixer.stopAll();
    var out: [Mixer.default_period_frames * mix_channels]f32 = undefined;
    try mixer.mix(&out);
    return rms(&out);
}

test "a sound behind a wall is already muffled in its first block, by how much the wall lets through" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var started = try startSteamAudio(&game);
    defer started.steam_audio.destroy();
    defer started.mixer.deinit();

    const open = try firstBlockThrough(&started.mixer, @splat(1));
    const thin = try firstBlockThrough(&started.mixer, .{ 0.25, 0.1, 0.03 });
    const thick = try firstBlockThrough(&started.mixer, .{ 0.015, 0.002, 0.001 });
    try testing.expect(open > 0);
    try testing.expect(thin < open * 0.5);
    try testing.expect(thick < thin * 0.2);
}

test "walls cover sounds the same on speakers" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    var started = try startSteamAudio(&game);
    defer started.steam_audio.destroy();
    defer started.mixer.deinit();

    started.mixer.setOutputMode(.speakers);
    const open = try firstBlockThrough(&started.mixer, @splat(1));
    const thick = try firstBlockThrough(&started.mixer, .{ 0.015, 0.002, 0.001 });
    try testing.expect(open > 0);
    try testing.expect(thick < open * 0.1);
}

/// Waits for the first voice to move to a new HRTF.
fn waitForHrtf(mixer: *Mixer) !void {
    const effects = mixer.voices.items[0].effects;
    for (0..1000) |_| {
        mixer.updateVoices();
        if (mixer.voices.items[0].effects != effects) return;
        try std.Io.sleep(testing.io, .fromMilliseconds(10), .awake);
    }
    return error.HrtfNeverLoaded;
}

test "a voice moves to a new HRTF while it plays, and a bad file keeps the old one" {
    var game: TestGame = undefined;
    try game.init();
    defer game.deinit();
    game.source.max_read_bytes = @import("test_sofa").data.len + 1;
    try game.tmp.dir.writeFile(testing.io, .{ .sub_path = "good.sofa", .data = @import("test_sofa").data });
    try game.tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.sofa", .data = "not a SOFA file" });
    var started = try startSteamAudio(&game);
    defer started.steam_audio.destroy();
    defer started.mixer.deinit();

    started.mixer.play(1, "/tone", .{ .loop = true, .emitter = .{ .position = .{ .x = 3, .y = 0, .z = 0 } } });
    var out: [4800]f32 = undefined;
    try started.mixer.mix(&out);
    const first_effects = started.mixer.voices.items[0].effects;

    started.mixer.setHrtf("/good");
    try waitForHrtf(&started.mixer);
    try testing.expect(started.mixer.voices.items[0].effects != first_effects);
    for (0..2) |_| try started.mixer.mix(&out);
    const after = rmsPerEar(&out);
    try testing.expect(after.right > after.left * 1.5);

    const kept = started.mixer.voices.items[0].effects;
    started.mixer.setHrtf("/bad");
    try std.Io.sleep(testing.io, .fromMilliseconds(100), .awake);
    started.mixer.updateVoices();
    try testing.expectEqual(kept, started.mixer.voices.items[0].effects);

    started.mixer.setHrtf("/missing");
    started.mixer.setHrtf("");
    try waitForHrtf(&started.mixer);
    try testing.expect(started.mixer.voices.items[0].effects != kept);
    for (0..2) |_| try started.mixer.mix(&out);
    const built_in = rmsPerEar(&out);
    try testing.expect(built_in.right > built_in.left * 1.5);
}
