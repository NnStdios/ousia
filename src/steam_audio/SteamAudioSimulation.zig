//! Works out what stands between each sound and the listener, the way round it,
//! and the room the listener is in, on a thread of its own and never the audio
//! thread. Results reach the audio thread through `Slot`'s and `Reverb`'s
//! atomics, as Steam Audio's own outputs are not synchronized.

const std = @import("std");
const core = @import("core");
const audio = @import("audio");
const phonon = @import("phonon");
const SteamAudioProbes = @import("SteamAudioProbes.zig");
const SteamAudioRoom = @import("SteamAudioRoom.zig");
const SteamAudioScene = @import("SteamAudioScene.zig");
const SteamAudioVoice = @import("SteamAudioVoice.zig");

const AcousticGeometry = core.AcousticGeometry;
const CornerGraph = audio.CornerGraph;
const Door = audio.Door;
const Emitter = audio.Emitter;
const Listener = audio.Listener;
const Routes = audio.Routes;
const Spatializer = audio.Spatializer;
const TriangleTree = audio.TriangleTree;
const log = core.log;
const Pose = core.math.Pose;
const Vec3 = core.math.Vec3;

/// Heap-allocated so its thread and the voices can point at it. Free with
/// `destroy`, once no voice holds a slot. Everything but `settle`, the slot
/// atomics, `reverb`, and `listenerAxes` is for the audio worker.
const SteamAudioSimulation = @This();

pub const Error = SteamAudioScene.Error || std.Thread.SpawnError;

const bands = phonon.IPL_NUM_BANDS;
/// Far past `Mixer.voices_max` and the voices fading out.
const slots_max = 128;
/// How big a sound is, metres, so it fades in and out of cover rather than
/// switching. The fraction of it the listener can reach is what gets through.
const source_radius = 1;
const occlusion_samples = 16;
/// Surfaces counted between a sound and the listener; a wall has two.
const transmission_hits_max = 4;
/// How often sounds look for a way round, at most: a path changes far more slowly than cover.
const path_interval_ns = 33 * std.time.ns_per_ms;
/// Sounds with a second way round at once, loudest first; every covered sound
/// keeps its best one. Each way costs as much as a voice's HRTF.
const second_ways_max = 24;
/// How often the room is looked up, at most: a room lasts for several steps.
const room_interval_ns = 100 * std.time.ns_per_ms;

/// Where one sound's simulation meets its voice. Lives as long as the
/// simulation, so a voice can read it on the audio thread with no lock.
pub const Slot = struct {
    source: phonon.IPLSource = null,
    /// Steam Audio's frame.
    position: [3]std.atomic.Value(f32) = @splat(.init(0)),
    in_use: std.atomic.Value(bool) = .init(false),
    /// Bumped when a voice takes or settles the slot, so a run that began
    /// before then cannot leave the slot's last sound's result.
    generation: std.atomic.Value(u32) = .init(0),
    /// 1 when nothing blocks it, 0 when nothing of the sound's size gets past.
    occlusion: std.atomic.Value(f32) = .init(1),
    transmission: [bands]std.atomic.Value(f32) = @splat(.init(1)),
    ways: [Routes.ways_max]WayRound = @splat(.{}),
    falloff: std.atomic.Value(Emitter.Falloff) = .init(.linear),
    distance_min: std.atomic.Value(f32) = .init(1),
    distance_max: std.atomic.Value(f32) = .init(32),
    rolloff: std.atomic.Value(f32) = .init(1),

    /// Moves the sound; takes effect at the next run.
    pub fn place(slot: *Slot, position: Vec3) void {
        const moved = SteamAudioScene.point(position);
        slot.position[0].store(moved.x, .monotonic);
        slot.position[1].store(moved.y, .monotonic);
        slot.position[2].store(moved.z, .monotonic);
        slot.in_use.store(true, .monotonic);
    }

    /// How the sound fades with distance, which a longer way round makes it do more.
    pub fn setAttenuation(slot: *Slot, curve: Emitter.Attenuation) void {
        slot.falloff.store(curve.falloff, .monotonic);
        slot.distance_min.store(curve.distance_min, .monotonic);
        slot.distance_max.store(curve.distance_max, .monotonic);
        slot.rolloff.store(curve.rolloff, .monotonic);
    }

    fn attenuation(slot: *const Slot) Emitter.Attenuation {
        return .{
            .falloff = slot.falloff.load(.monotonic),
            .distance_min = slot.distance_min.load(.monotonic),
            .distance_max = slot.distance_max.load(.monotonic),
            .rolloff = slot.rolloff.load(.monotonic),
        };
    }

    fn steamPosition(slot: *const Slot) phonon.IPLVector3 {
        return .{ .x = slot.position[0].load(.monotonic), .y = slot.position[1].load(.monotonic), .z = slot.position[2].load(.monotonic) };
    }

    fn inputs(slot: *const Slot) phonon.IPLSimulationInputs {
        return sourceInputs(slot.steamPosition());
    }

    fn clear(slot: *Slot) void {
        slot.occlusion.store(1, .monotonic);
        for (&slot.transmission) |*band| band.store(1, .monotonic);
        for (&slot.ways) |*way| way.clear();
    }

    /// Hands out `found`, keeping each way in the place nearest its direction,
    /// so a way that moves is followed rather than faded out and in again.
    fn publishWays(slot: *Slot, found: []const Routes.Way) void {
        var taken: [Routes.ways_max]bool = @splat(false);
        for (found) |way| {
            var best: usize = 0;
            var closest: f32 = -2;
            for (&slot.ways, taken, 0..) |*target, is_taken, index| {
                if (is_taken) continue;
                const nearness = if (target.isSilent()) -1 else target.heading().dot(way.direction);
                if (nearness > closest) {
                    closest = nearness;
                    best = index;
                }
            }
            slot.ways[best].publish(way);
            taken[best] = true;
        }
        for (&slot.ways, taken) |*target, is_taken| {
            if (!is_taken) target.clear();
        }
    }

    fn publish(slot: *Slot, source: phonon.IPLSource) void {
        var outputs: phonon.IPLSimulationOutputs = undefined;
        phonon.iplSourceGetOutputs(source, phonon.IPL_SIMULATIONFLAGS_DIRECT, &outputs);
        slot.occlusion.store(outputs.direct.occlusion, .monotonic);
        for (&slot.transmission, outputs.direct.transmission) |*band, value| band.store(value, .monotonic);
    }
};

/// One way a sound arrives other than straight at the listener.
pub const WayRound = struct {
    /// What arrives, next to going straight to the listener.
    gains: [bands]std.atomic.Value(f32) = @splat(.init(0)),
    /// The world direction it arrives from. Stays once `gains` drop to 0, so a
    /// way fades out where it was.
    direction: [3]std.atomic.Value(f32) = .{ .init(0), .init(0), .init(1) },

    fn clear(way: *WayRound) void {
        for (&way.gains) |*band| band.store(0, .monotonic);
    }

    fn publish(place: *WayRound, way: Routes.Way) void {
        for (&place.gains, way.gains) |*band, gain| band.store(gain, .monotonic);
        storeVector(&place.direction, way.direction);
    }

    fn isSilent(way: *const WayRound) bool {
        for (&way.gains) |*band| {
            if (band.load(.monotonic) != 0) return false;
        }
        return true;
    }

    pub fn heading(way: *const WayRound) Vec3 {
        return loadVector(&way.direction);
    }
};

/// The room around the listener, as the shared reverb reads it on the audio thread.
pub const Reverb = struct {
    /// Null until the room has been looked up once. Steam Audio's own buffer
    /// swap makes this safe to read while later lookups run.
    ir: std.atomic.Value(phonon.IPLReflectionEffectIR) = .init(null),
    times: [bands]std.atomic.Value(f32) = @splat(.init(0)),
    eq: [bands]std.atomic.Value(f32) = @splat(.init(1)),
    delay: std.atomic.Value(i32) = .init(0),
    channels: std.atomic.Value(i32) = .init(0),
    samples: std.atomic.Value(i32) = .init(0),
    enabled: std.atomic.Value(bool) = .init(true),
    volume: std.atomic.Value(f32) = .init(1),
    /// See `Spatializer.Reflections.reverb_covered_share`.
    covered_share: std.atomic.Value(f32) = .init(0.25),
    /// Through speakers: pan it, as an HRTF is wrong there.
    panned: std.atomic.Value(bool) = .init(false),
};

/// What one kind of work has cost since it was last logged.
const Cost = struct {
    runs: std.atomic.Value(u64) = .init(0),
    busy_ns: std.atomic.Value(u64) = .init(0),
    busy_ns_peak: std.atomic.Value(u64) = .init(0),

    fn add(cost: *Cost, spent_ns: u64) void {
        _ = cost.runs.fetchAdd(1, .monotonic);
        _ = cost.busy_ns.fetchAdd(spent_ns, .monotonic);
        _ = cost.busy_ns_peak.fetchMax(spent_ns, .monotonic);
    }

    fn logAndReset(cost: *Cost, name: []const u8) void {
        const runs = cost.runs.swap(0, .monotonic);
        const busy_ns = cost.busy_ns.swap(0, .monotonic);
        const average_ms = if (runs == 0) 0 else @as(f64, @floatFromInt(busy_ns)) / @as(f64, @floatFromInt(runs)) / 1e6;
        log.info(.audio, "{s}: {d} runs, {d:.3} ms on average, slowest {d:.3} ms", .{ name, runs, average_ms, @as(f64, @floatFromInt(cost.busy_ns_peak.swap(0, .monotonic))) / 1e6 });
    }
};

gpa: std.mem.Allocator,
io: std.Io,
scene: SteamAudioScene,
simulator: phonon.IPLSimulator = null,
/// Answers for one sound about to start, as it cannot wait for the next run.
/// A simulator of its own, so the two run side by side on the same scene.
settler: phonon.IPLSimulator = null,
settler_source: phonon.IPLSource = null,
slots: [slots_max]Slot = @splat(.{}),
free_slots: [slots_max]*Slot = undefined,
free_slots_len: usize = 0,
/// From a map's bake; null without one, and then so is everything below that needs it.
batch: phonon.IPLProbeBatch = null,
/// One per body. `routes` reads them, and `mutex` guards writes from the
/// thread against `settle`.
doors: []Door,
tree: TriangleTree,
/// `linker` has it to itself until `graph_linked`.
graph: CornerGraph,
/// Links `graph`, which takes too long on a big map to keep sounds waiting.
linker: ?std.Thread = null,
graph_linked: std.atomic.Value(bool) = .init(false),
/// Null until `graph` is linked, and then no covered sound comes the way
/// round. Made on the thread; `mutex` guards that and `publish` against
/// `settle`'s `find`.
paths: ?Paths = null,
/// Where `routes` last looked from, so standing still costs nothing.
routes_listener: ?Vec3 = null,
/// A door has moved since `routes` last looked.
routes_stale: bool = false,
room_simulator: phonon.IPLSimulator = null,
room_source: phonon.IPLSource = null,
/// Where the room was last looked up, so standing still costs nothing.
room_position: ?phonon.IPLVector3 = null,
reverb: Reverb = .{},
pathing_enabled: std.atomic.Value(bool) = .init(true),
thread: ?std.Thread = null,
/// Steam Audio's frame.
listener: [3]std.atomic.Value(f32) = @splat(.init(0)),
/// World axes of the listener, as `Listener.Axes`.
listener_right: [3]std.atomic.Value(f32) = .{ .init(1), .init(0), .init(0) },
listener_up: [3]std.atomic.Value(f32) = .{ .init(0), .init(1), .init(0) },
listener_ahead: [3]std.atomic.Value(f32) = .{ .init(0), .init(0), .init(1) },
enabled: std.atomic.Value(bool) = .init(true),
interval_ns: std.atomic.Value(u64),
quit: std.atomic.Value(bool) = .init(false),
/// Guards `pending_poses` and what slots are told, and keeps a scene commit off `settler`'s run.
mutex: std.Io.Mutex = .init,
/// Per body: the newest pose asked for, until the thread takes it.
pending_poses: []?Pose,
pending_moved: []bool,
poses_moved: std.atomic.Value(bool) = .init(false),
/// Finished runs, ever.
runs: std.atomic.Value(u64) = .init(0),
/// Counts runs of the thread, to pace what runs less often.
run_index: u64 = 0,
occlusion_cost: Cost = .{},
path_cost: Cost = .{},
room_cost: Cost = .{},

/// Builds `geometry`'s scene, slow for a big map, and starts running at
/// `rate_hz`. `baked` is what `SteamAudioProbes.bake` wrote for this world, only
/// read during the call; without it, or if it will not load, sounds get occlusion alone.
pub fn create(gpa: std.mem.Allocator, io: std.Io, context: phonon.IPLContext, audio_settings: phonon.IPLAudioSettings, geometry: *const AcousticGeometry, baked: ?[]const u8, rate_hz: u32) Error!*SteamAudioSimulation {
    const simulation = try gpa.create(SteamAudioSimulation);
    errdefer gpa.destroy(simulation);
    const pending_poses = try gpa.alloc(?Pose, geometry.bodies.len);
    errdefer gpa.free(pending_poses);
    const pending_moved = try gpa.alloc(bool, geometry.bodies.len);
    errdefer gpa.free(pending_moved);
    @memset(pending_moved, false);
    const doors = try gpa.alloc(Door, geometry.bodies.len);
    errdefer gpa.free(doors);
    for (doors, geometry.bodies, geometry.body_poses, 0..) |*door, body, pose, index| {
        door.* = .init(body.bounds() orelse .{ .min = .zero, .max = .zero }, geometry.bodyTransmission(index) orelse @splat(1), pose);
    }
    var tree: TriangleTree = try .init(gpa, geometry.world, geometry.surfaces);
    errdefer tree.deinit();
    var graph: CornerGraph = try .init(gpa, geometry.world, &tree);
    errdefer graph.deinit();
    simulation.* = .{
        .gpa = gpa,
        .io = io,
        .scene = undefined,
        .interval_ns = .init(intervalNs(rate_hz)),
        .pending_poses = pending_poses,
        .pending_moved = pending_moved,
        .doors = doors,
        .tree = tree,
        .graph = graph,
    };
    try simulation.scene.init(gpa, context, geometry);
    errdefer simulation.scene.deinit();
    errdefer simulation.releaseSteamAudio();
    simulation.simulator = try createSimulator(context, audio_settings, simulation.scene.scene);
    simulation.settler = try createSimulator(context, audio_settings, simulation.scene.scene);
    simulation.settler_source = try createSource(simulation.settler);
    for (&simulation.slots, 0..) |*slot, i| {
        slot.source = try createSource(simulation.simulator);
        simulation.free_slots[i] = slot;
    }
    simulation.free_slots_len = slots_max;
    phonon.iplSimulatorCommit(simulation.simulator);
    phonon.iplSimulatorCommit(simulation.settler);
    if (baked) |bytes| simulation.useBake(context, audio_settings, bytes) catch |err| {
        log.warn(.audio, "cannot use this map's baked sound, so it gets occlusion alone: {t}", .{err});
        simulation.releaseBake();
    };
    simulation.thread = try std.Thread.spawn(.{}, run, .{simulation});
    errdefer simulation.joinThreads();
    // Last, as it changes `graph`, which the cleanup above has a copy of.
    simulation.linker = try std.Thread.spawn(.{}, linkGraph, .{simulation});
    return simulation;
}

fn linkGraph(simulation: *SteamAudioSimulation) void {
    const linked = simulation.graph.link(simulation.gpa, &simulation.tree, &simulation.quit) catch |err| {
        return log.warn(.audio, "sounds will not come round corners: {t}", .{err});
    };
    if (linked) simulation.graph_linked.store(true, .release);
}

fn joinThreads(simulation: *SteamAudioSimulation) void {
    simulation.quit.store(true, .monotonic);
    if (simulation.linker) |linker| linker.join();
    if (simulation.thread) |thread| thread.join();
}

pub fn destroy(simulation: *SteamAudioSimulation) void {
    simulation.joinThreads();
    simulation.releaseSteamAudio();
    simulation.scene.deinit();
    const gpa = simulation.gpa;
    if (simulation.paths) |*paths| paths.deinit(gpa);
    simulation.graph.deinit();
    simulation.tree.deinit();
    gpa.free(simulation.pending_poses);
    gpa.free(simulation.pending_moved);
    gpa.free(simulation.doors);
    gpa.destroy(simulation);
}

fn useBake(simulation: *SteamAudioSimulation, context: phonon.IPLContext, audio_settings: phonon.IPLAudioSettings, bytes: []const u8) Error!void {
    simulation.batch = try SteamAudioProbes.load(context, bytes);
    const scene = simulation.scene.scene;
    var settings: phonon.IPLSimulationSettings = .{
        .flags = phonon.IPL_SIMULATIONFLAGS_REFLECTIONS,
        .sceneType = phonon.IPL_SCENETYPE_DEFAULT,
        .reflectionType = phonon.IPL_REFLECTIONEFFECTTYPE_HYBRID,
        // Unused by baked data, but a simulator cannot be made without them.
        .maxNumRays = 1024,
        .numDiffuseSamples = 32,
        .maxDuration = SteamAudioProbes.reverb_seconds,
        .maxOrder = SteamAudioProbes.reverb_order,
        .maxNumSources = 1,
        .numThreads = 1,
        .rayBatchSize = 1,
        .samplingRate = audio_settings.samplingRate,
        .frameSize = audio_settings.frameSize,
    };
    try check(phonon.iplSimulatorCreate(context, &settings, &simulation.room_simulator));
    phonon.iplSimulatorSetScene(simulation.room_simulator, scene);
    phonon.iplSimulatorAddProbeBatch(simulation.room_simulator, simulation.batch);
    var source_settings: phonon.IPLSourceSettings = .{ .flags = phonon.IPL_SIMULATIONFLAGS_REFLECTIONS };
    try check(phonon.iplSourceCreate(simulation.room_simulator, &source_settings, &simulation.room_source));
    phonon.iplSourceAdd(simulation.room_source, simulation.room_simulator);
    phonon.iplSimulatorCommit(simulation.room_simulator);
}

fn releaseBake(simulation: *SteamAudioSimulation) void {
    if (simulation.room_source != null) phonon.iplSourceRelease(&simulation.room_source);
    if (simulation.room_simulator != null) phonon.iplSimulatorRelease(&simulation.room_simulator);
    if (simulation.batch != null) phonon.iplProbeBatchRelease(&simulation.batch);
}

fn releaseSteamAudio(simulation: *SteamAudioSimulation) void {
    simulation.releaseBake();
    for (&simulation.slots) |*slot| {
        if (slot.source != null) phonon.iplSourceRelease(&slot.source);
    }
    if (simulation.settler_source != null) phonon.iplSourceRelease(&simulation.settler_source);
    if (simulation.settler != null) phonon.iplSimulatorRelease(&simulation.settler);
    if (simulation.simulator != null) phonon.iplSimulatorRelease(&simulation.simulator);
}

/// A slot for a new voice, or null if all are taken, when it plays uncovered.
pub fn takeSlot(simulation: *SteamAudioSimulation) ?*Slot {
    if (simulation.free_slots_len == 0) return null;
    simulation.free_slots_len -= 1;
    const slot = simulation.free_slots[simulation.free_slots_len];
    _ = slot.generation.fetchAdd(1, .monotonic);
    slot.clear();
    return slot;
}

pub fn giveSlot(simulation: *SteamAudioSimulation, slot: *Slot) void {
    slot.in_use.store(false, .monotonic);
    simulation.free_slots[simulation.free_slots_len] = slot;
    simulation.free_slots_len += 1;
}

/// Moves the ears; takes effect at the next run. Their axes are in effect at once.
pub fn setListener(simulation: *SteamAudioSimulation, position: Vec3, axes: Listener.Axes) void {
    const moved = SteamAudioScene.point(position);
    simulation.listener[0].store(moved.x, .monotonic);
    simulation.listener[1].store(moved.y, .monotonic);
    simulation.listener[2].store(moved.z, .monotonic);
    storeVector(&simulation.listener_right, axes.right);
    storeVector(&simulation.listener_up, axes.up);
    storeVector(&simulation.listener_ahead, axes.ahead);
}

/// The listener's own axes. Any thread, including the audio thread.
pub fn listenerAxes(simulation: *const SteamAudioSimulation) Listener.Axes {
    return .{ .right = loadVector(&simulation.listener_right), .up = loadVector(&simulation.listener_up), .ahead = loadVector(&simulation.listener_ahead) };
}

fn storeVector(stored: *[3]std.atomic.Value(f32), vector: Vec3) void {
    stored[0].store(vector.x, .monotonic);
    stored[1].store(vector.y, .monotonic);
    stored[2].store(vector.z, .monotonic);
}

fn loadVector(stored: *const [3]std.atomic.Value(f32)) Vec3 {
    return .{ .x = stored[0].load(.monotonic), .y = stored[1].load(.monotonic), .z = stored[2].load(.monotonic) };
}

/// Moves body `index`, or takes it away if `pose` is null, by the next run.
pub fn setBodyPose(simulation: *SteamAudioSimulation, index: usize, pose: ?Pose) void {
    if (index >= simulation.pending_poses.len) return;
    simulation.mutex.lockUncancelable(simulation.io);
    defer simulation.mutex.unlock(simulation.io);
    simulation.pending_poses[index] = pose;
    simulation.pending_moved[index] = true;
    simulation.poses_moved.store(true, .monotonic);
}

/// Turns simulation on or off, and sets how often it runs. Off, every sound plays uncovered.
pub fn configure(simulation: *SteamAudioSimulation, enabled: bool, rate_hz: u32) void {
    simulation.enabled.store(enabled, .monotonic);
    simulation.interval_ns.store(intervalNs(rate_hz), .monotonic);
}

/// Sets how the room rings and whether sounds look for ways round.
pub fn configureReflections(simulation: *SteamAudioSimulation, reflections: Spatializer.Reflections) void {
    simulation.reverb.enabled.store(reflections.reverb, .monotonic);
    simulation.reverb.volume.store(reflections.reverb_volume, .monotonic);
    simulation.reverb.covered_share.store(reflections.reverb_covered_share, .monotonic);
    simulation.pathing_enabled.store(reflections.pathing, .monotonic);
}

/// Whether the map's bake gives it a room to reverberate in.
pub fn hasRoom(simulation: *const SteamAudioSimulation) bool {
    return simulation.room_simulator != null;
}

/// Answers for `slot` at once, so a sound's very first block is already behind
/// whatever covers it, and coming the way round. Not for the audio thread.
pub fn settle(simulation: *SteamAudioSimulation, slot: *Slot) void {
    _ = slot.generation.fetchAdd(1, .monotonic);
    if (!simulation.enabled.load(.monotonic)) return slot.clear();
    var inputs = slot.inputs();
    var shared = simulation.sharedInputs();
    simulation.mutex.lockUncancelable(simulation.io);
    defer simulation.mutex.unlock(simulation.io);
    phonon.iplSimulatorSetSharedInputs(simulation.settler, phonon.IPL_SIMULATIONFLAGS_DIRECT, &shared);
    phonon.iplSourceSetInputs(simulation.settler_source, phonon.IPL_SIMULATIONFLAGS_DIRECT, &inputs);
    phonon.iplSimulatorRunDirect(simulation.settler);
    slot.publish(simulation.settler_source);
    var ways: [Routes.ways_max]Routes.Way = undefined;
    const found = if (simulation.paths) |*paths| simulation.findWays(paths, slot, paths.settle_candidates, &ways) else 0;
    slot.publishWays(ways[0..found]);
}

/// Logs what runs have cost since the last call.
pub fn logStats(simulation: *SteamAudioSimulation) void {
    simulation.occlusion_cost.logAndReset("occlusion");
    simulation.path_cost.logAndReset("paths");
    if (simulation.batch == null) return;
    simulation.room_cost.logAndReset("room");
}

fn run(simulation: *SteamAudioSimulation) void {
    while (!simulation.quit.load(.monotonic)) {
        const started = std.Io.Timestamp.now(simulation.io, .awake);
        simulation.runOnce();
        const spent = simulation.nsSince(started);
        _ = simulation.runs.fetchAdd(1, .release);
        const rest = simulation.interval_ns.load(.monotonic) -| spent;
        std.Io.sleep(simulation.io, .fromNanoseconds(@intCast(rest)), .awake) catch return;
    }
}

fn nsSince(simulation: *const SteamAudioSimulation, started: std.Io.Timestamp) u64 {
    return @intCast(started.durationTo(std.Io.Timestamp.now(simulation.io, .awake)).toNanoseconds());
}

fn runOnce(simulation: *SteamAudioSimulation) void {
    simulation.commitPoses();
    simulation.run_index +%= 1;
    if (simulation.isTurn(room_interval_ns)) simulation.timed(&simulation.room_cost, updateRoom);
    if (!simulation.enabled.load(.monotonic)) {
        for (&simulation.slots) |*slot| slot.clear();
        return;
    }
    simulation.timed(&simulation.occlusion_cost, runDirect);
    if (simulation.isTurn(path_interval_ns)) simulation.timed(&simulation.path_cost, followPaths);
}

/// Whether this run is due for work done every `interval_ns`, or as near as
/// the run rate allows.
fn isTurn(simulation: *const SteamAudioSimulation, interval_ns: u64) bool {
    const run_ns = simulation.interval_ns.load(.monotonic);
    return simulation.run_index % @max((interval_ns + run_ns / 2) / run_ns, 1) == 0;
}

fn timed(simulation: *SteamAudioSimulation, cost: *Cost, comptime work: fn (*SteamAudioSimulation) void) void {
    const started = std.Io.Timestamp.now(simulation.io, .awake);
    work(simulation);
    cost.add(simulation.nsSince(started));
}

fn runDirect(simulation: *SteamAudioSimulation) void {
    var shared = simulation.sharedInputs();
    phonon.iplSimulatorSetSharedInputs(simulation.simulator, phonon.IPL_SIMULATIONFLAGS_DIRECT, &shared);
    var generations: [slots_max]u32 = undefined;
    for (&simulation.slots, &generations) |*slot, *generation| {
        generation.* = slot.generation.load(.monotonic);
        var inputs = if (slot.in_use.load(.monotonic)) slot.inputs() else idleInputs();
        phonon.iplSourceSetInputs(slot.source, phonon.IPL_SIMULATIONFLAGS_DIRECT, &inputs);
    }
    phonon.iplSimulatorRunDirect(simulation.simulator);
    // Held from the check to the end of publishing, or a sound settled in between would get its old result back.
    simulation.mutex.lockUncancelable(simulation.io);
    defer simulation.mutex.unlock(simulation.io);
    for (&simulation.slots, generations) |*slot, generation| {
        if (!slot.in_use.load(.monotonic) or slot.generation.load(.monotonic) != generation) continue;
        slot.publish(slot.source);
    }
}

fn followPaths(simulation: *SteamAudioSimulation) void {
    if (simulation.paths == null) simulation.makePaths();
    const paths = if (simulation.paths) |*made| made else return;
    simulation.updateRoutes(&paths.routes);
    var found: [slots_max]SlotWays = undefined;
    var count: usize = 0;
    for (&simulation.slots) |*slot| {
        if (!slot.in_use.load(.monotonic)) continue;
        const generation = slot.generation.load(.monotonic);
        found[count] = .{ .slot = slot, .generation = generation };
        found[count].count = simulation.findWays(paths, slot, paths.candidates, &found[count].ways);
        count += 1;
    }
    std.mem.sort(SlotWays, found[0..count], {}, SlotWays.louderFirst);
    simulation.mutex.lockUncancelable(simulation.io);
    defer simulation.mutex.unlock(simulation.io);
    for (found[0..count], 0..) |*entry, rank| {
        if (entry.slot.generation.load(.monotonic) != entry.generation) continue;
        entry.slot.publishWays(entry.ways[0..if (rank < second_ways_max) entry.count else @min(entry.count, 1)]);
    }
}

/// One run's answer for one slot.
const SlotWays = struct {
    slot: *Slot,
    generation: u32,
    ways: [Routes.ways_max]Routes.Way = undefined,
    count: usize = 0,

    fn loudness(entry: SlotWays) f32 {
        if (entry.count == 0) return 0;
        return std.mem.max(f32, &entry.ways[0].gains);
    }

    fn louderFirst(_: void, a: SlotWays, b: SlotWays) bool {
        return a.loudness() > b.loudness();
    }
};

/// Fills `paths` in, if the graph is ready for it.
fn makePaths(simulation: *SteamAudioSimulation) void {
    // Swapped, so a failure is not tried again every run.
    if (!simulation.graph_linked.swap(false, .acquire)) return;
    const made = Paths.init(simulation.gpa, &simulation.tree, &simulation.graph, simulation.doors) catch |err| {
        return log.warn(.audio, "sounds will not come round corners: {t}", .{err});
    };
    simulation.mutex.lockUncancelable(simulation.io);
    defer simulation.mutex.unlock(simulation.io);
    simulation.paths = made;
}

/// The ways round, and working space to look them up in.
const Paths = struct {
    routes: Routes,
    /// For the thread.
    candidates: []Routes.Candidate,
    /// For `settle`, on the worker.
    settle_candidates: []Routes.Candidate,

    fn init(gpa: std.mem.Allocator, tree: *const TriangleTree, graph: *const CornerGraph, doors: []const Door) std.mem.Allocator.Error!Paths {
        var routes: Routes = try .init(gpa, tree, graph, doors);
        errdefer routes.deinit();
        const candidates = try gpa.alloc(Routes.Candidate, routes.candidatesLength());
        errdefer gpa.free(candidates);
        return .{ .routes = routes, .candidates = candidates, .settle_candidates = try gpa.alloc(Routes.Candidate, candidates.len) };
    }

    fn deinit(paths: *Paths, gpa: std.mem.Allocator) void {
        gpa.free(paths.candidates);
        gpa.free(paths.settle_candidates);
        paths.routes.deinit();
    }
};

fn updateRoutes(simulation: *SteamAudioSimulation, routes: *Routes) void {
    const listener = SteamAudioScene.worldPoint(simulation.listenerPosition());
    if (simulation.routes_listener) |last| {
        if (std.meta.eql(last, listener) and !simulation.routes_stale) return;
    }
    simulation.routes_listener = listener;
    simulation.routes_stale = false;
    routes.update(listener);
    simulation.mutex.lockUncancelable(simulation.io);
    defer simulation.mutex.unlock(simulation.io);
    routes.publish();
}

/// Fills `ways` with how `slot`'s sound gets round what covers it, gains next
/// to going straight to the listener, and returns how many there are.
fn findWays(simulation: *const SteamAudioSimulation, paths: *const Paths, slot: *const Slot, candidates: []Routes.Candidate, ways: *[Routes.ways_max]Routes.Way) usize {
    if (slot.occlusion.load(.monotonic) >= 1 or !simulation.pathing_enabled.load(.monotonic)) return 0;
    const position = SteamAudioScene.worldPoint(slot.steamPosition());
    const emitter: Emitter = .{ .position = .zero, .attenuation = slot.attenuation() };
    const straight_distance = position.sub(SteamAudioScene.worldPoint(simulation.listenerPosition())).length();
    const straight = emitter.gainAt(straight_distance);
    if (straight == 0) return 0;
    const found = paths.routes.find(position, candidates, ways);
    for (ways[0..found]) |*way| {
        const ratio = emitter.gainAt(@max(way.length, straight_distance)) / straight;
        for (&way.gains) |*gain| gain.* *= ratio;
    }
    return found;
}

/// Looks up the room around the listener, if they have moved since the last time.
fn updateRoom(simulation: *SteamAudioSimulation) void {
    if (simulation.room_simulator == null or !simulation.reverb.enabled.load(.monotonic)) return;
    const position = simulation.listenerPosition();
    if (simulation.room_position) |last| {
        if (std.meta.eql(last, position)) return;
    }
    simulation.room_position = position;
    var shared: phonon.IPLSimulationSharedInputs = .{
        .listener = space(position),
        .duration = SteamAudioProbes.reverb_seconds,
        .order = SteamAudioProbes.reverb_order,
        .irradianceMinDistance = SteamAudioProbes.irradiance_distance_min,
    };
    phonon.iplSimulatorSetSharedInputs(simulation.room_simulator, phonon.IPL_SIMULATIONFLAGS_REFLECTIONS, &shared);
    var inputs: phonon.IPLSimulationInputs = .{
        .flags = phonon.IPL_SIMULATIONFLAGS_REFLECTIONS,
        .source = space(position),
        .reverbScale = @splat(1),
        .hybridReverbTransitionTime = SteamAudioProbes.reverb_seconds,
        .hybridReverbOverlapPercent = SteamAudioProbes.reverb_overlap,
        .baked = phonon.IPL_TRUE,
        .bakedDataIdentifier = SteamAudioProbes.reverb_layer,
    };
    phonon.iplSourceSetInputs(simulation.room_source, phonon.IPL_SIMULATIONFLAGS_REFLECTIONS, &inputs);
    phonon.iplSimulatorRunReflections(simulation.room_simulator);
    var outputs: phonon.IPLSimulationOutputs = undefined;
    phonon.iplSourceGetOutputs(simulation.room_source, phonon.IPL_SIMULATIONFLAGS_REFLECTIONS, &outputs);
    const reverb = &simulation.reverb;
    // Empty until a probe has been in reach, as there is no room to show yet.
    if (outputs.reflections.numChannels == 0) return;
    for (&reverb.times, outputs.reflections.reverbTimes) |*band, value| band.store(value, .monotonic);
    for (&reverb.eq, outputs.reflections.eq) |*band, value| band.store(value, .monotonic);
    reverb.delay.store(outputs.reflections.delay, .monotonic);
    reverb.channels.store(outputs.reflections.numChannels, .monotonic);
    reverb.samples.store(outputs.reflections.irSize, .monotonic);
    reverb.ir.store(outputs.reflections.ir, .monotonic);
}

fn commitPoses(simulation: *SteamAudioSimulation) void {
    if (!simulation.poses_moved.swap(false, .monotonic)) return;
    simulation.mutex.lockUncancelable(simulation.io);
    defer simulation.mutex.unlock(simulation.io);
    for (simulation.pending_poses, simulation.pending_moved, 0..) |pose, *moved, index| {
        if (moved.*) {
            simulation.scene.setBodyPose(index, pose);
            simulation.doors[index].move(pose);
            simulation.routes_stale = true;
        }
        moved.* = false;
    }
    simulation.scene.commit();
}

fn sharedInputs(simulation: *const SteamAudioSimulation) phonon.IPLSimulationSharedInputs {
    return .{ .listener = space(simulation.listenerPosition()) };
}

fn listenerPosition(simulation: *const SteamAudioSimulation) phonon.IPLVector3 {
    return .{ .x = simulation.listener[0].load(.monotonic), .y = simulation.listener[1].load(.monotonic), .z = simulation.listener[2].load(.monotonic) };
}

fn sourceInputs(position: phonon.IPLVector3) phonon.IPLSimulationInputs {
    return .{
        .flags = phonon.IPL_SIMULATIONFLAGS_DIRECT,
        .directFlags = phonon.IPL_DIRECTSIMULATIONFLAGS_OCCLUSION | phonon.IPL_DIRECTSIMULATIONFLAGS_TRANSMISSION,
        .source = space(position),
        .occlusionType = phonon.IPL_OCCLUSIONTYPE_VOLUMETRIC,
        .occlusionRadius = source_radius,
        .numOcclusionSamples = occlusion_samples,
        .numTransmissionRays = transmission_hits_max,
    };
}

/// For a slot no voice holds, which then costs next to nothing to run.
fn idleInputs() phonon.IPLSimulationInputs {
    return .{ .flags = phonon.IPL_SIMULATIONFLAGS_DIRECT, .source = space(.{}) };
}

/// Occlusion only reads the origin; the axes are there to be valid.
fn space(origin: phonon.IPLVector3) phonon.IPLCoordinateSpace3 {
    return .{ .right = .{ .x = 1 }, .up = .{ .y = 1 }, .ahead = .{ .z = -1 }, .origin = origin };
}

fn intervalNs(rate_hz: u32) u64 {
    return std.time.ns_per_s / @max(rate_hz, 1);
}

fn createSimulator(context: phonon.IPLContext, audio_settings: phonon.IPLAudioSettings, scene: phonon.IPLScene) Error!phonon.IPLSimulator {
    var settings: phonon.IPLSimulationSettings = .{
        .flags = phonon.IPL_SIMULATIONFLAGS_DIRECT,
        .sceneType = phonon.IPL_SCENETYPE_DEFAULT,
        .maxNumOcclusionSamples = occlusion_samples,
        .samplingRate = audio_settings.samplingRate,
        .frameSize = audio_settings.frameSize,
    };
    var simulator: phonon.IPLSimulator = null;
    try check(phonon.iplSimulatorCreate(context, &settings, &simulator));
    phonon.iplSimulatorSetScene(simulator, scene);
    return simulator;
}

fn createSource(simulator: phonon.IPLSimulator) Error!phonon.IPLSource {
    var settings: phonon.IPLSourceSettings = .{ .flags = phonon.IPL_SIMULATIONFLAGS_DIRECT };
    var source: phonon.IPLSource = null;
    try check(phonon.iplSourceCreate(simulator, &settings, &source));
    phonon.iplSourceAdd(source, simulator);
    return source;
}

fn check(status: phonon.IPLerror) Error!void {
    if (status != phonon.IPL_STATUS_SUCCESS) return error.SteamAudioFailed;
}

const testing = std.testing;
const test_map = @import("acoustic_test_map");
const Acoustic = core.material_format.Acoustic;

const concrete: Acoustic = .{ .transmission = .{ 0.015, 0.002, 0.001 } };
const test_block_frames = 128;
const test_sample_rate = 48000;
const test_audio_settings: phonon.IPLAudioSettings = .{ .samplingRate = test_sample_rate, .frameSize = test_block_frames };

/// A wall 20 m wide and tall across X = 0, of `concrete`.
const wall_vertices = [_]Vec3{
    .{ .x = 0, .y = -10, .z = -10 }, .{ .x = 0, .y = -10, .z = 10 },
    .{ .x = 0, .y = 10, .z = 10 },   .{ .x = 0, .y = 10, .z = -10 },
};
const wall_triangles = [_][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };
const wall_map: core.map_format.Map = .{
    .materials = &.{.{ .substance = .{ .sound = concrete } }},
    .collision_vertices = &wall_vertices,
    .collision_triangles = &wall_triangles,
    .collision_materials = &.{ 0, 0 },
};
/// The same wall as a door, with nothing else in the world.
const door_map: core.map_format.Map = .{
    .materials = &.{.{ .substance = .{ .sound = concrete } }},
    .movers = &.{.{ .kind = .door, .surface_count = 1, .collision_vertex_count = 4, .collision_triangle_count = 2 }},
    .mover_surfaces = &.{.{ .first_index = 0, .index_count = 6, .material = 0 }},
    .mover_collision_vertices = &wall_vertices,
    .mover_collision_triangles = &wall_triangles,
};

const TestWorld = struct {
    context: phonon.IPLContext,
    geometry: *AcousticGeometry,
    simulation: *SteamAudioSimulation,

    fn init(map: core.map_format.Map, bake: bool) !TestWorld {
        var context_settings: phonon.IPLContextSettings = .{ .version = phonon.STEAMAUDIO_VERSION };
        var context: phonon.IPLContext = null;
        try check(phonon.iplContextCreate(&context_settings, &context));
        errdefer phonon.iplContextRelease(&context);
        const geometry: *AcousticGeometry = try .create(testing.allocator, map);
        errdefer geometry.destroy();
        const audio_settings: phonon.IPLAudioSettings = .{ .samplingRate = test_sample_rate, .frameSize = test_block_frames };
        const baked = if (bake) try SteamAudioProbes.bake(testing.allocator, context, geometry, test_bake, null) else null;
        defer if (baked) |bytes| testing.allocator.free(bytes);
        const simulation = try create(testing.allocator, testing.io, context, audio_settings, geometry, baked, 240);
        simulation.setTestListener(.{ .x = -2, .y = 0, .z = 0 });
        return .{ .context = context, .geometry = geometry, .simulation = simulation };
    }

    fn deinit(world: *TestWorld) void {
        world.simulation.destroy();
        world.geometry.destroy();
        phonon.iplContextRelease(&world.context);
    }

    /// The caller releases it.
    fn createHrtf(world: *TestWorld) !phonon.IPLHRTF {
        var audio_settings = test_audio_settings;
        var hrtf_settings: phonon.IPLHRTFSettings = .{ .type = phonon.IPL_HRTFTYPE_DEFAULT, .volume = 1, .normType = phonon.IPL_HRTFNORMTYPE_NONE };
        var hrtf: phonon.IPLHRTF = null;
        try check(phonon.iplHRTFCreate(world.context, &audio_settings, &hrtf_settings, &hrtf));
        return hrtf;
    }

    /// What `settle` says of a sound at `position`.
    fn occlusionAt(world: *TestWorld, position: Vec3) f32 {
        const slot = world.simulation.takeSlot().?;
        defer world.simulation.giveSlot(slot);
        slot.place(position);
        world.simulation.settle(slot);
        return slot.occlusion.load(.monotonic);
    }

    /// Returns once the room has been looked up, however slowly that gets its turn.
    fn waitForRoom(world: *TestWorld) !void {
        for (0..2000) |_| {
            if (world.simulation.reverb.ir.load(.monotonic) != null) return;
            try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }

    /// Returns once sounds have had time to look for a way round from where the listener now is.
    fn waitForRoutes(world: *TestWorld) !void {
        for (0..2000) |_| {
            if (world.hasPaths()) break;
            try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        } else return error.Timeout;
        const runs_per_path_turn = path_interval_ns / (std.time.ns_per_s / 240) + 2;
        for (0..runs_per_path_turn) |_| try world.waitForRuns();
    }

    fn hasPaths(world: *TestWorld) bool {
        world.simulation.mutex.lockUncancelable(testing.io);
        defer world.simulation.mutex.unlock(testing.io);
        return world.simulation.paths != null;
    }

    /// Returns once a whole run has started and finished since the call.
    fn waitForRuns(world: *TestWorld) !void {
        const target = world.simulation.runs.load(.acquire) + 2;
        for (0..2000) |_| {
            if (world.simulation.runs.load(.acquire) >= target) return;
            try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }
};

fn setTestListener(simulation: *SteamAudioSimulation, position: Vec3) void {
    simulation.setListener(position, (Listener{}).axes());
}

test "a sound in the open is uncovered, and one behind a wall takes the wall's transmission" {
    var world: TestWorld = try .init(wall_map, false);
    defer world.deinit();
    try testing.expectEqual(1, world.occlusionAt(.{ .x = -4, .y = 0, .z = 0 }));

    const slot = world.simulation.takeSlot().?;
    defer world.simulation.giveSlot(slot);
    slot.place(.{ .x = 4, .y = 0, .z = 0 });
    world.simulation.settle(slot);
    try testing.expectEqual(0, slot.occlusion.load(.monotonic));
    for (&slot.transmission, concrete.transmission) |*band, expected| {
        try testing.expectApproxEqAbs(expected, band.load(.monotonic), 1e-5);
    }
}

test "a closed wall lets through exactly its transmission, halved at double its reference thickness" {
    var map = wall_map;
    map.materials = &.{.{ .substance = .{ .sound = .{ .transmission = concrete.transmission, .reference_thickness = 0.1 } } }};
    map.collision_vertices = &.{
        .{ .x = -0.1, .y = -10, .z = -10 }, .{ .x = -0.1, .y = -10, .z = 10 }, .{ .x = -0.1, .y = 10, .z = 10 },
        .{ .x = 0.1, .y = -10, .z = -10 },  .{ .x = 0.1, .y = -10, .z = 10 },  .{ .x = 0.1, .y = 10, .z = 10 },
    };
    map.collision_triangles = &.{ .{ 0, 1, 2 }, .{ 3, 5, 4 } };
    map.collision_thickness = &.{ 0.2, 0.2 };
    var world: TestWorld = try .init(map, false);
    defer world.deinit();
    const slot = world.simulation.takeSlot().?;
    defer world.simulation.giveSlot(slot);
    slot.place(.{ .x = 4, .y = 1, .z = 5 });
    world.simulation.settle(slot);
    try testing.expectApproxEqRel(concrete.transmission[0] / 2, slot.transmission[0].load(.monotonic), 1e-3);
}

test "a sound fades as it moves behind cover, with no jump from open to shut" {
    const half_wall = [_]Vec3{
        .{ .x = 0, .y = -10, .z = 0 }, .{ .x = 0, .y = -10, .z = 20 },
        .{ .x = 0, .y = 10, .z = 20 }, .{ .x = 0, .y = 10, .z = 0 },
    };
    var map = wall_map;
    map.collision_vertices = &half_wall;
    var world: TestWorld = try .init(map, false);
    defer world.deinit();

    var last: f32 = 1;
    var between = false;
    var z: f32 = -2;
    while (z < 2) : (z += 0.1) {
        const occlusion = world.occlusionAt(.{ .x = 2, .y = 0, .z = z });
        try testing.expect(@abs(occlusion - last) < 0.3);
        between = between or (occlusion > 0.1 and occlusion < 0.9);
        last = occlusion;
    }
    try testing.expect(between);
    try testing.expectEqual(0, last);
}

test "the simulation thread follows a sound and leaves a slot nobody holds alone" {
    var world: TestWorld = try .init(wall_map, false);
    defer world.deinit();
    const slot = world.simulation.takeSlot().?;
    slot.place(.{ .x = -4, .y = 0, .z = 0 });
    world.simulation.settle(slot);
    try testing.expectEqual(1, slot.occlusion.load(.monotonic));

    slot.place(.{ .x = 4, .y = 0, .z = 0 });
    try world.waitForRuns();
    try testing.expectEqual(0, slot.occlusion.load(.monotonic));

    world.simulation.giveSlot(slot);
    slot.clear();
    try world.waitForRuns();
    try testing.expectEqual(1, slot.occlusion.load(.monotonic));
}

test "a sound that has settled never gets back what the thread found where it was before" {
    var world: TestWorld = try .init(wall_map, false);
    defer world.deinit();
    world.simulation.interval_ns.store(1, .monotonic); // as often as it can
    const slot = world.simulation.takeSlot().?;
    defer world.simulation.giveSlot(slot);
    const started = std.Io.Timestamp.now(testing.io, .awake);
    var is_open = false;
    while (world.simulation.nsSince(started) < 400 * std.time.ns_per_ms) : (is_open = !is_open) {
        slot.place(.{ .x = if (is_open) -4 else 4, .y = 0, .z = 0 });
        world.simulation.settle(slot);
        for (0..200) |_| {
            try testing.expectEqual(@as(f32, if (is_open) 1 else 0), slot.occlusion.load(.monotonic));
            std.atomic.spinLoopHint();
        }
    }
}

test "a door blocks where it is, and not once it has moved aside or broken" {
    var world: TestWorld = try .init(door_map, false);
    defer world.deinit();
    const behind: Vec3 = .{ .x = 4, .y = 0, .z = 0 };
    try testing.expectEqual(0, world.occlusionAt(behind));

    world.simulation.setBodyPose(0, .{ .position = .{ .x = 0, .y = 0, .z = 30 } });
    try world.waitForRuns();
    try testing.expectEqual(1, world.occlusionAt(behind));

    const turned: Pose = .{ .position = .{ .x = 4, .y = 0, .z = 3 }, .rotation = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, std.math.pi / 4.0) };
    world.simulation.setBodyPose(0, turned);
    try world.waitForRuns();
    const facing = turned.rotation.rotate(.{ .x = 1, .y = 0, .z = 0 });
    const near_its_edge = turned.apply(.{ .x = 0, .y = 0, .z = 8 });
    const past_its_edge = turned.apply(.{ .x = 0, .y = 0, .z = 12 });
    world.simulation.setTestListener(near_its_edge.sub(facing.scale(2)));
    try testing.expectEqual(0, world.occlusionAt(near_its_edge.add(facing.scale(2))));
    world.simulation.setTestListener(past_its_edge.sub(facing.scale(2)));
    try testing.expectEqual(1, world.occlusionAt(past_its_edge.add(facing.scale(2))));

    world.simulation.setBodyPose(0, null);
    try world.waitForRuns();
    world.simulation.setTestListener(near_its_edge.sub(facing.scale(2)));
    try testing.expectEqual(1, world.occlusionAt(near_its_edge.add(facing.scale(2))));

    world.simulation.setTestListener(.{ .x = -2, .y = 0, .z = 0 });
    world.simulation.setBodyPose(0, .{});
    try world.waitForRuns();
    try testing.expectEqual(0, world.occlusionAt(behind));
}

test "turned off, every sound is uncovered at once" {
    var world: TestWorld = try .init(wall_map, false);
    defer world.deinit();
    const behind: Vec3 = .{ .x = 4, .y = 0, .z = 0 };
    const slot = world.simulation.takeSlot().?;
    defer world.simulation.giveSlot(slot);
    slot.place(behind);
    world.simulation.settle(slot);
    try testing.expectEqual(0, slot.occlusion.load(.monotonic));

    world.simulation.configure(false, 60);
    try testing.expectEqual(1, world.occlusionAt(behind));
    world.simulation.configure(false, 240);
    try world.waitForRuns();
    try testing.expectEqual(1, slot.occlusion.load(.monotonic));
}

/// Walks `step` metres at a time from `start` for `steps` steps, with a sound
/// at `sound`, calling `check_step` with each answer.
fn sweepWays(world: *TestWorld, sound: Vec3, start: Vec3, step: Vec3, steps: u32, context: anytype, comptime check_step: anytype) !void {
    const slot = world.simulation.takeSlot().?;
    defer world.simulation.giveSlot(slot);
    slot.setAttenuation(.{ .falloff = .inverse });
    slot.place(sound);
    for (0..steps) |index| {
        const listener = start.add(step.scale(@floatFromInt(index)));
        world.simulation.setTestListener(listener);
        try world.waitForRoutes();
        world.simulation.settle(slot);
        try check_step(context, world, slot, listener);
    }
}

const WallSweep = struct {
    /// The loudest band of the loudest way at the last step.
    last_gain: ?f32 = null,

    fn check(sweep: *WallSweep, world: *TestWorld, slot: *const Slot, listener: Vec3) !void {
        var loudest: f32 = 0;
        for (&slot.ways) |*way| {
            if (way.isSilent()) continue;
            loudest = @max(loudest, way.gains[0].load(.monotonic));
            const towards = listener.add(way.heading().scale(0.2));
            if (world.simulation.tree.blocked(listener, towards)) return error.ThroughAWall;
        }
        if (slot.occlusion.load(.monotonic) == 0 and loudest == 0) return error.NoWayRound;
        if (sweep.last_gain) |last| {
            if (loudest > 0 and @abs(loudest - last) > 0.2) return error.GainJumped;
        }
        sweep.last_gain = if (loudest > 0) loudest else null;
    }
};

test "behind the acoustic wall a sound always comes round it, never through it, with no jumps" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var world: TestWorld = try .init(try test_map.create(arena.allocator()), false);
    defer world.deinit();
    const spawn: Vec3 = .{ .x = 3, .y = 1.65, .z = -12 };
    const along: Vec3 = .{ .x = 0.25, .y = 0, .z = 0 };
    for ([_]f32{ -8.8, -8, -6 }) |z| {
        var sweep: WallSweep = .{};
        try sweepWays(&world, spawn, .{ .x = -15, .y = 1.65, .z = z }, along, 56, &sweep, WallSweep.check);
    }
}

test "from behind the wall's end a sound arrives at that end, and from over the wall too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var world: TestWorld = try .init(try test_map.create(arena.allocator()), false);
    defer world.deinit();
    world.simulation.setTestListener(.{ .x = -0.9, .y = 1.65, .z = -8.8 });
    try world.waitForRoutes();
    const slot = world.simulation.takeSlot().?;
    defer world.simulation.giveSlot(slot);
    slot.place(.{ .x = 3, .y = 1.65, .z = -12 });
    world.simulation.settle(slot);
    var first_way_at_end = false;
    var ways_heard: u32 = 0;
    for (&slot.ways) |*way| {
        if (way.isSilent()) continue;
        ways_heard += 1;
        first_way_at_end = first_way_at_end or way.heading().x > 0.95;
    }
    try testing.expect(first_way_at_end);
    try testing.expectEqual(2, ways_heard);
}

const test_bake: SteamAudioProbes.Params = .{
    .probe_spacing = 1.5,
    .rays = 256,
    .diffuse_samples = 32,
    .bounces = 4,
    .simulated_seconds = 0.5,
};

/// Two rooms 8 m deep, either side of X = 0, joined by a doorway from Z = 2 to
/// 4, and the wall they share otherwise solid.
const two_rooms_vertices = [_]Vec3{
    .{ .x = -8, .y = 0, .z = -4 }, .{ .x = -8, .y = 0, .z = 4 }, .{ .x = 8, .y = 0, .z = 4 }, .{ .x = 8, .y = 0, .z = -4 },
    .{ .x = -8, .y = 3, .z = -4 }, .{ .x = -8, .y = 3, .z = 4 }, .{ .x = 8, .y = 3, .z = 4 }, .{ .x = 8, .y = 3, .z = -4 },
    .{ .x = 0, .y = 0, .z = -4 },  .{ .x = 0, .y = 0, .z = 2 },  .{ .x = 0, .y = 3, .z = 2 }, .{ .x = 0, .y = 3, .z = -4 },
};
const two_rooms_triangles = [_][3]u32{
    .{ 0, 2, 1 },  .{ 0, 3, 2 },
    .{ 4, 5, 6 },  .{ 4, 6, 7 },
    .{ 0, 1, 5 },  .{ 0, 5, 4 },
    .{ 3, 6, 2 },  .{ 3, 7, 6 },
    .{ 0, 4, 7 },  .{ 0, 7, 3 },
    .{ 1, 2, 6 },  .{ 1, 6, 5 },
    .{ 8, 9, 10 }, .{ 8, 10, 11 },
};
const two_rooms: core.map_format.Map = .{
    .materials = &.{.{ .substance = .{ .sound = concrete } }},
    .collision_vertices = &two_rooms_vertices,
    .collision_triangles = &two_rooms_triangles,
};
/// A door filling the doorway of `two_rooms`, in the world's own space.
const doorway_vertices = [_]Vec3{
    .{ .x = 0, .y = 0, .z = 2 }, .{ .x = 0, .y = 0, .z = 4 }, .{ .x = 0, .y = 3, .z = 4 }, .{ .x = 0, .y = 3, .z = 2 },
};
const doorway_triangles = [_][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };

test "a sound behind a wall arrives from the doorway, quieter for the longer way" {
    var world: TestWorld = try .init(two_rooms, true);
    defer world.deinit();
    world.simulation.setTestListener(.{ .x = -4, .y = 1.5, .z = -3 });
    try world.waitForRoutes();
    const slot = world.simulation.takeSlot().?;
    defer world.simulation.giveSlot(slot);
    slot.setAttenuation(.{ .falloff = .inverse });
    slot.place(.{ .x = 4, .y = 1.5, .z = -3 });
    world.simulation.settle(slot);
    try testing.expectEqual(0, slot.occlusion.load(.monotonic));
    for (&slot.ways[0].gains) |*band| {
        const gain = band.load(.monotonic);
        try testing.expect(gain > 0 and gain < 1);
    }
    // Straight on is +X; the doorway is well towards +Z of that.
    try testing.expect(slot.ways[0].direction[2].load(.monotonic) > 0.3);
    try testing.expect(slot.ways[0].direction[0].load(.monotonic) > 0);
}

test "a shut door takes its transmission off a path through it, and an open one nothing" {
    var map = two_rooms;
    map.movers = &.{.{ .kind = .door, .surface_count = 1, .collision_vertex_count = 4, .collision_triangle_count = 2 }};
    map.mover_surfaces = &.{.{ .first_index = 0, .index_count = 6, .material = 0 }};
    map.mover_collision_vertices = &doorway_vertices;
    map.mover_collision_triangles = &doorway_triangles;
    var world: TestWorld = try .init(map, true);
    defer world.deinit();
    world.simulation.setTestListener(.{ .x = -4, .y = 1.5, .z = -3 });
    try world.waitForRoutes();
    const slot = world.simulation.takeSlot().?;
    defer world.simulation.giveSlot(slot);
    slot.setAttenuation(.{ .falloff = .inverse });
    slot.place(.{ .x = 4, .y = 1.5, .z = -3 });

    world.simulation.settle(slot);
    const shut = slot.ways[0].gains[1].load(.monotonic);
    try testing.expect(shut > 0);

    world.simulation.setBodyPose(0, null);
    try world.waitForRuns();
    world.simulation.settle(slot);
    const open = slot.ways[0].gains[1].load(.monotonic);
    try testing.expect(shut < open * concrete.transmission[1] * 2);
}

test "a sound in plain sight takes no path" {
    var world: TestWorld = try .init(two_rooms, true);
    defer world.deinit();
    world.simulation.setTestListener(.{ .x = -6, .y = 1.5, .z = 0 });
    const slot = world.simulation.takeSlot().?;
    defer world.simulation.giveSlot(slot);
    slot.place(.{ .x = -3, .y = 1.5, .z = 0 });
    world.simulation.settle(slot);
    try testing.expectEqual(1, slot.occlusion.load(.monotonic));
    try testing.expectEqual(0, slot.ways[0].gains[0].load(.monotonic));
}

test "turning paths off leaves a covered sound with only what passes through" {
    var world: TestWorld = try .init(two_rooms, true);
    defer world.deinit();
    world.simulation.configureReflections(.{ .pathing = false });
    world.simulation.setTestListener(.{ .x = -4, .y = 1.5, .z = -3 });
    try world.waitForRoutes();
    const slot = world.simulation.takeSlot().?;
    defer world.simulation.giveSlot(slot);
    slot.place(.{ .x = 4, .y = 1.5, .z = -3 });
    world.simulation.settle(slot);
    try testing.expectEqual(0, slot.ways[0].gains[0].load(.monotonic));
}

test "the room around the listener is found from the bake, and a map without one has none" {
    var baked_world: TestWorld = try .init(two_rooms, true);
    defer baked_world.deinit();
    try testing.expect(baked_world.simulation.hasRoom());
    baked_world.simulation.setTestListener(.{ .x = -4, .y = 1.5, .z = 0 });
    try baked_world.waitForRoom();
    const reverb = &baked_world.simulation.reverb;
    try testing.expectEqual(SteamAudioProbes.reverb_channels, reverb.channels.load(.monotonic));
    try testing.expect(reverb.times[0].load(.monotonic) > 0);

    var plain_world: TestWorld = try .init(two_rooms, false);
    defer plain_world.deinit();
    try testing.expect(!plain_world.simulation.hasRoom());
}

test "the shared reverb rings on after what fed it has stopped" {
    var world: TestWorld = try .init(two_rooms, true);
    defer world.deinit();
    world.simulation.setTestListener(.{ .x = -4, .y = 1.5, .z = 0 });
    try world.waitForRoom();

    var hrtf = try world.createHrtf();
    defer phonon.iplHRTFRelease(&hrtf);
    var room: SteamAudioRoom = undefined;
    try room.init(world.context, hrtf, test_audio_settings, world.simulation);
    defer room.deinit();
    const effect = room.effect();

    var frames: [test_block_frames * 2]f32 = @splat(0);
    @memset(frames[0..32], 1);
    effect.process(effect.ctx, &frames, frames[0..0]);
    var loudest: f32 = 0;
    for (0..64) |_| {
        @memset(&frames, 0);
        effect.process(effect.ctx, &frames, frames[0..0]);
        for (frames) |sample| loudest = @max(loudest, @abs(sample));
    }
    try testing.expect(loudest > 1e-4);
}

/// One voice in a `TestWorld`, playing a steady tone, with distance taken out
/// so only what covers it changes its level.
const TestVoice = struct {
    voice: SteamAudioVoice,
    hrtf: phonon.IPLHRTF,

    /// Fills in `test_voice`, which must not move until `deinit`.
    fn init(test_voice: *TestVoice, world: *TestWorld) !void {
        test_voice.hrtf = try world.createHrtf();
        errdefer phonon.iplHRTFRelease(&test_voice.hrtf);
        try test_voice.voice.init(world.context, test_voice.hrtf, test_audio_settings);
        test_voice.voice.attach(world.simulation);
    }

    fn deinit(test_voice: *TestVoice) void {
        test_voice.voice.detach();
        test_voice.voice.deinit();
        phonon.iplHRTFRelease(&test_voice.hrtf);
    }

    /// How loud a tone of `hz` at `position` comes out, with 1 the tone itself.
    fn levels(test_voice: *TestVoice, position: Vec3, hz: f32) Levels {
        const voice = &test_voice.voice;
        voice.place(.{ .direction = .{ .x = 0, .y = 0, .z = 1 }, .distance = 0, .gain = 1, .precise = false, .panned = false, .position = position, .attenuation = .{}, .centre_radius = 0 });
        voice.settle();
        const effect = voice.effect();
        const settling_blocks = 32;
        const measured_blocks = 32;
        var frame_number: u32 = 0;
        var send_sum: f32 = 0;
        var ears_sum: f32 = 0;
        var input_sum: f32 = 0;
        for (0..settling_blocks + measured_blocks) |block| {
            var frames: [test_block_frames * 2]f32 = undefined;
            var send: [test_block_frames * 2]f32 = undefined;
            var input_block: f32 = 0;
            for (0..test_block_frames) |frame| {
                const seconds = @as(f32, @floatFromInt(frame_number)) / test_sample_rate;
                const sample = @sin(2 * std.math.pi * hz * seconds);
                frames[frame * 2] = sample;
                frames[frame * 2 + 1] = sample;
                input_block += sample * sample;
                frame_number += 1;
            }
            effect.process(effect.ctx, &frames, &send);
            if (block < settling_blocks) continue;
            input_sum += input_block;
            for (0..test_block_frames) |frame| {
                send_sum += send[frame * 2] * send[frame * 2];
                ears_sum += (frames[frame * 2] * frames[frame * 2] + frames[frame * 2 + 1] * frames[frame * 2 + 1]) / 2;
            }
        }
        return .{ .send = @sqrt(send_sum / input_sum), .ears = @sqrt(ears_sum / input_sum) };
    }

    const Levels = struct { send: f32, ears: f32 };
};

const low_tone_hz = 100;
const high_tone_hz = 14000;

test "a fully covered sound still feeds the room its share, muffled, while the ears stay covered" {
    var world: TestWorld = try .init(wall_map, false);
    defer world.deinit();
    var test_voice: TestVoice = undefined;
    try test_voice.init(&world);
    defer test_voice.deinit();
    const open: Vec3 = .{ .x = -4, .y = 0, .z = 0 };
    const behind: Vec3 = .{ .x = 4, .y = 0, .z = 0 };

    const open_low = test_voice.levels(open, low_tone_hz);
    const covered_low = test_voice.levels(behind, low_tone_hz);
    try testing.expectApproxEqRel(1, open_low.send, 0.05);
    try testing.expectApproxEqRel(0.25, covered_low.send / open_low.send, 0.1);
    try testing.expect(covered_low.ears < open_low.ears * 0.03);

    const open_high = test_voice.levels(open, high_tone_hz);
    const covered_high = test_voice.levels(behind, high_tone_hz);
    try testing.expect(covered_high.send / open_high.send < covered_low.send / open_low.send * 0.5);
    try testing.expect(covered_high.send > 0);
}

test "the covered share follows its setting, from nothing to the whole sound" {
    var world: TestWorld = try .init(wall_map, false);
    defer world.deinit();
    var test_voice: TestVoice = undefined;
    try test_voice.init(&world);
    defer test_voice.deinit();
    const behind: Vec3 = .{ .x = 4, .y = 0, .z = 0 };

    world.simulation.configureReflections(.{ .reverb_covered_share = 0 });
    try testing.expect(test_voice.levels(behind, low_tone_hz).send < 0.03);
    world.simulation.configureReflections(.{ .reverb_covered_share = 1 });
    try testing.expectApproxEqRel(1, test_voice.levels(behind, low_tone_hz).send, 0.05);
}

test "walking along a wall, a sound behind it never drops below its share of the room" {
    var world: TestWorld = try .init(two_rooms, true);
    defer world.deinit();
    var test_voice: TestVoice = undefined;
    try test_voice.init(&world);
    defer test_voice.deinit();
    const behind: Vec3 = .{ .x = 4, .y = 1.5, .z = -3 };

    for ([_]f32{ -0.05, -0.5, -1.5, -3 }) |x| {
        var z: f32 = -3.75;
        while (z <= 3.75) : (z += 0.25) {
            world.simulation.setTestListener(.{ .x = x, .y = 1.5, .z = z });
            const send = test_voice.levels(behind, low_tone_hz).send;
            try testing.expect(send > 0.22);
            try testing.expect(send < 1.05);
        }
    }
}
