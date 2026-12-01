//! Baked sound data as Steam Audio holds it: a probe batch with a reverb layer.
//! `assetc` bakes it and the game loads it, both from here, so the two always agree.

const std = @import("std");
const core = @import("core");
const phonon = @import("phonon");
const SteamAudioScene = @import("SteamAudioScene.zig");

const AcousticGeometry = core.AcousticGeometry;
const Vec3 = core.math.Vec3;

pub const Error = SteamAudioScene.Error;

/// Seconds of reverb saved at each probe, and rendered by convolution. Past
/// this the reverb is parametric: 1 s on 8 voices missed the deadline at p99.
pub const reverb_seconds: f32 = 0.25;
/// Order 1 is 4 channels; reverb has no sharp directions for more to show.
pub const reverb_order = 1;
/// Share of `reverb_seconds` over which convolution hands over to the parametric tail.
pub const reverb_overlap = 0.25;
pub const reverb_channels = 4;
pub const irradiance_distance_min: f32 = 1;

/// The room around the listener: with the sound at the listener's own probe,
/// the only reflections a bake can hold for sounds that move.
pub const reverb_layer: phonon.IPLBakedDataIdentifier = .{ .type = phonon.IPL_BAKEDDATATYPE_REFLECTIONS, .variation = phonon.IPL_BAKEDDATAVARIATION_REVERB };

/// How a bake trades quality for time.
pub const Params = struct {
    /// Distance between probes, m.
    probe_spacing: f32 = 2,
    /// Height of probes above the floor, m: about a player's ears.
    probe_height: f32 = 1.5,
    /// Rays traced from each probe.
    rays: u32 = 8192,
    /// Directions tried when a ray scatters off a surface.
    diffuse_samples: u32 = 1024,
    /// Times each ray reflects.
    bounces: u32 = 32,
    /// Seconds of reverb measured to find how long it rings, though only
    /// `reverb_seconds` of it is kept.
    simulated_seconds: f32 = 2,
    thread_count: u32 = 1,
};

/// Decides which probes a bake keeps, such as those not inside a wall.
pub const ProbeFilter = struct {
    ctx: *const anyopaque,
    /// `position` is in world metres.
    keep: *const fn (ctx: *const anyopaque, position: Vec3) bool,
};

/// A context for `bake` outside the game. Free with `releaseContext`.
pub fn createContext() Error!phonon.IPLContext {
    var settings: phonon.IPLContextSettings = .{ .version = phonon.STEAMAUDIO_VERSION, .simdLevel = phonon.IPL_SIMDLEVEL_AVX2 };
    var context: phonon.IPLContext = null;
    try check(phonon.iplContextCreate(&settings, &context));
    return context;
}

pub fn releaseContext(context: phonon.IPLContext) void {
    var released = context;
    phonon.iplContextRelease(&released);
}

/// Bakes `geometry`'s world and returns the serialized probe batch, or null if
/// no probe found a floor. Slow. The caller owns the result.
pub fn bake(gpa: std.mem.Allocator, context: phonon.IPLContext, geometry: *const AcousticGeometry, params: Params, filter: ?ProbeFilter) Error!?[]u8 {
    var world = geometry.*;
    world.bodies = &.{};
    world.body_poses = &.{};
    var scene: SteamAudioScene = undefined;
    try scene.init(gpa, context, &world);
    defer scene.deinit();

    var batch: phonon.IPLProbeBatch = null;
    try check(phonon.iplProbeBatchCreate(context, &batch));
    defer phonon.iplProbeBatchRelease(&batch);
    if (!try addProbes(context, scene.scene, batch, world.world, params, filter)) return null;
    phonon.iplProbeBatchCommit(batch);

    var reflections: phonon.IPLReflectionsBakeParams = .{
        .scene = scene.scene,
        .probeBatch = batch,
        .sceneType = phonon.IPL_SCENETYPE_DEFAULT,
        .identifier = reverb_layer,
        .bakeFlags = phonon.IPL_REFLECTIONSBAKEFLAGS_BAKECONVOLUTION | phonon.IPL_REFLECTIONSBAKEFLAGS_BAKEPARAMETRIC,
        .numRays = @intCast(params.rays),
        .numDiffuseSamples = @intCast(params.diffuse_samples),
        .numBounces = @intCast(params.bounces),
        .simulatedDuration = params.simulated_seconds,
        .savedDuration = reverb_seconds,
        .order = reverb_order,
        .numThreads = @intCast(params.thread_count),
        .rayBatchSize = 1,
        .irradianceMinDistance = irradiance_distance_min,
        .bakeBatchSize = 1,
    };
    phonon.iplReflectionsBakerBake(context, &reflections, null, null);

    var settings: phonon.IPLSerializedObjectSettings = .{};
    var serialized: phonon.IPLSerializedObject = null;
    try check(phonon.iplSerializedObjectCreate(context, &settings, &serialized));
    defer phonon.iplSerializedObjectRelease(&serialized);
    phonon.iplProbeBatchSave(batch, serialized);
    const data = phonon.iplSerializedObjectGetData(serialized);
    return try gpa.dupe(u8, data[0..phonon.iplSerializedObjectGetSize(serialized)]);
}

/// A probe batch from what `bake` returned, ready to add to a simulator.
/// `bytes` is only read during the call. Free with `iplProbeBatchRelease`.
pub fn load(context: phonon.IPLContext, bytes: []const u8) Error!phonon.IPLProbeBatch {
    var settings: phonon.IPLSerializedObjectSettings = .{ .data = @constCast(bytes.ptr), .size = bytes.len };
    var serialized: phonon.IPLSerializedObject = null;
    try check(phonon.iplSerializedObjectCreate(context, &settings, &serialized));
    defer phonon.iplSerializedObjectRelease(&serialized);
    var batch: phonon.IPLProbeBatch = null;
    try check(phonon.iplProbeBatchLoad(context, serialized, &batch));
    phonon.iplProbeBatchCommit(batch);
    return batch;
}

/// Places probes over every floor of `world`; false if none landed.
fn addProbes(context: phonon.IPLContext, scene: phonon.IPLScene, batch: phonon.IPLProbeBatch, world: AcousticGeometry.Mesh, params: Params, filter: ?ProbeFilter) Error!bool {
    var probes: phonon.IPLProbeArray = null;
    try check(phonon.iplProbeArrayCreate(context, &probes));
    defer phonon.iplProbeArrayRelease(&probes);
    var generation: phonon.IPLProbeGenerationParams = .{
        .type = phonon.IPL_PROBEGENERATIONTYPE_UNIFORMFLOOR,
        .spacing = params.probe_spacing,
        .height = params.probe_height,
        .transform = probeVolume(world),
    };
    phonon.iplProbeArrayGenerateProbes(probes, scene, &generation);
    var kept = false;
    for (0..@intCast(phonon.iplProbeArrayGetNumProbes(probes))) |i| {
        const probe = phonon.iplProbeArrayGetProbe(probes, @intCast(i));
        if (filter) |wanted| {
            if (!wanted.keep(wanted.ctx, SteamAudioScene.worldPoint(probe.center))) continue;
        }
        phonon.iplProbeBatchAddProbe(batch, probe);
        kept = true;
    }
    return kept;
}

/// A box round `world` with room above its highest point, for rays to start
/// from. `probe_generator.cpp` maps a cube centred on the origin, not the
/// corner-based one `phonon.h` describes.
fn probeVolume(world: AcousticGeometry.Mesh) phonon.IPLMatrix4x4 {
    const margin = 1;
    var low: [3]f32 = @splat(std.math.inf(f32));
    var high: [3]f32 = @splat(-std.math.inf(f32));
    for (world.vertices) |vertex| {
        const moved = SteamAudioScene.point(vertex);
        for (&low, &high, [3]f32{ moved.x, moved.y, moved.z }) |*min, *max, value| {
            min.* = @min(min.*, value);
            max.* = @max(max.*, value);
        }
    }
    const size = [3]f32{ high[0] - low[0] + 2 * margin, high[1] - low[1] + 2 * margin, high[2] - low[2] + 2 * margin };
    return .{ .elements = .{
        .{ size[0], 0, 0, (low[0] + high[0]) / 2 },
        .{ 0, size[1], 0, (low[1] + high[1]) / 2 },
        .{ 0, 0, size[2], (low[2] + high[2]) / 2 },
        .{ 0, 0, 0, 1 },
    } };
}

fn check(status: phonon.IPLerror) Error!void {
    if (status != phonon.IPL_STATUS_SUCCESS) return error.SteamAudioFailed;
}
