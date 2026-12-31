//! Every living particle, on the GPU: moved, buried, and born by
//! `shaders/particle_simulate.slang` at the start of a frame. The CPU only
//! hands over bursts and never knows where a particle is. With none alive,
//! nothing is recorded.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const barrier = @import("barrier.zig");
const ComputePipeline = @import("ComputePipeline.zig");
const ComputePrograms = @import("ComputePrograms.zig").ComputePrograms;
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const GpuTimers = @import("GpuTimers.zig");
const ParticleCollisions = @import("ParticleCollisions.zig");
const ParticleKinds = @import("ParticleKinds.zig");
const ParticleSort = @import("ParticleSort.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const RetiredBuffers = @import("Retired.zig").Retired(GpuBuffer);
const Textures = @import("Textures.zig");
const ParticleBurst = @import("../ParticleBurst.zig");
const ParticleBursts = @import("../ParticleBursts.zig");
const ParticleCounts = @import("../ParticleCounts.zig");
const ParticleEmitter = @import("../ParticleEmitter.zig");
const Weather = @import("../Weather.zig");

const log = core.log;

/// Owns its buffers and pipelines; free with `deinit` once the GPU is done
/// with them. Main thread only.
pub const ParticlePool = @This();

pub const Error = ComputePipeline.Error || GpuBuffer.Error || FrameArena.Error;

/// The most particles alive at once, whatever `Renderer.setParticlesMax` asks for.
/// Set by the build option of the same name.
pub const particles_limit = @import("build_options").particles_limit;
/// How many are allowed unless `Renderer.setParticlesMax` changes it.
pub const particles_max_default = 16384;
/// The fewest slots a pool is made with.
const capacity_min = 16384;
/// Particles a group of a pass over many takes. Must match
/// `particle_group_size` in `shaders/particle_model.slang`.
const group_size = 64;
/// The most groups Vulkan promises a dispatch may have.
const groups_max = 65535;
/// The slots of the largest pool, whole blocks of the sort.
const capacity_max = @max(capacity_min, std.mem.alignForward(u32, particles_limit, ParticleSort.block_keys));

/// Must match `ParticleState` in `shaders/particle_model.slang`.
const State = extern struct {
    position: [3]f32,
    age: f32,
    velocity: [3]f32,
    lifetime: f32,
    rotation: f32,
    spin: f32,
    sizes: u32,
    kind: u32,
};

/// Must match `ParticleBurst` in `shaders/particle_model.slang`.
const GpuBurst = extern struct {
    origin: [3]f32,
    first: u32,
    count: u32,
    kind: u32,
    seed: u32,
    seconds: f32,
    lifetime: [2]f32,
    speed: [2]f32,
    start_radius: [2]f32,
    size_start: [2]f32,
    size_end: [2]f32,
    spin: [2]f32,
    velocity: [3]f32,
    flatness: f32,
};

/// Must match `ParticleCounters` in `shaders/particle_model.slang`.
pub const Counters = extern struct {
    alive: u32,
    survivors: u32,
    dead: u32,
    accepted: u32,
    alive_base: u32,
    dead_base: u32,
    dropped: u32,
    visible: u32,
    misordered: u32,
    padding: [3]u32,
};

/// Must match `PoolConstants` in `shaders/particle_simulate.slang`.
const Constants = extern struct {
    particles: vk.DeviceAddress,
    dead: vk.DeviceAddress,
    alive_before: vk.DeviceAddress,
    alive: vk.DeviceAddress,
    counters: vk.DeviceAddress,
    alive_groups: vk.DeviceAddress,
    kinds: vk.DeviceAddress,
    bursts: vk.DeviceAddress,
    world: vk.DeviceAddress,
    burst_count: u32,
    requested: u32,
    alive_max: u32,
    capacity: u32,
    seconds: f32,
    padding: u32 = 0,
};

/// The colliding ones also move particles that do not, a little slower.
const Entry = enum { reset, simulate, simulateColliding, plan, spawn, spawnColliding };

/// Where each part of the pool's buffer starts, for a pool of some capacity.
const Offsets = struct {
    particles: u64,
    dead: u64,
    alive: [2]u64,
    counters: u64,
    alive_groups: u64,
    size: u64,

    fn of(capacity: u32) Offsets {
        const slots: u64 = capacity;
        const dead = slots * @sizeOf(State);
        const alive = dead + slots * @sizeOf(u32);
        const counters = alive + 2 * slots * @sizeOf(u32);
        const alive_groups = counters + @sizeOf(Counters);
        return .{
            .particles = 0,
            .dead = dead,
            .alive = .{ alive, alive + slots * @sizeOf(u32) },
            .counters = counters,
            .alive_groups = alive_groups,
            .size = alive_groups + @sizeOf(vk.DispatchIndirectCommand),
        };
    }
};

const Storage = struct {
    buffer: GpuBuffer,
    /// Slots, whole blocks of the sort.
    capacity: u32,
    offsets: Offsets,
    /// Whether it must be emptied before it is used.
    needs_reset: bool = true,
    /// The alive list written last.
    current: u1 = 0,
};

/// Written by `prepare` for `record`.
const Prepared = struct {
    kinds: vk.DeviceAddress,
    bursts: vk.DeviceAddress,
    /// What particles collide with; null when none do.
    world: ?vk.DeviceAddress,
    burst_count: u32,
    requested: u32,
};

/// The particles of the frame `prepare` was called for, once recorded, as
/// the passes that show them read them.
pub const Living = struct {
    /// Of `State`, by slot.
    particles: vk.DeviceAddress,
    /// Slots of those alive.
    alive: vk.DeviceAddress,
    counters: vk.DeviceAddress,
    /// Of `ParticleKinds.GpuKind`.
    kinds: vk.DeviceAddress,
    /// What they collide with, a `ParticleCollisions.GpuWorld`; null when none do.
    world: ?vk.DeviceAddress,
    /// A `vk.DispatchIndirectCommand` for a group per `particle_group_size` alive.
    groups: vk.Buffer,
    groups_offset: u64,
    /// Slots in the pool.
    capacity: u32,
    /// No more are alive than this.
    count_max: u32,
    /// Whether they are to be drawn far to near; see `ParticleEmitter.sorted`.
    is_sorted: bool,
};

/// The weather going on.
const RunningWeather = struct {
    emitters: [Weather.emitters_max]ParticleEmitter = undefined,
    counts: [Weather.emitters_max]u32 = undefined,
    /// Null for what got none.
    kinds: [Weather.emitters_max]?u32 = undefined,
    len: usize = 0,

    fn isOf(running: *const RunningWeather, emitters: []const ParticleEmitter) bool {
        if (running.len != emitters.len) return false;
        for (running.emitters[0..running.len], emitters) |a, b| if (!std.meta.eql(a, b)) return false;
        return true;
    }
};

/// The counters of a frame slot's last frame, for the CPU to read.
const Readback = struct {
    buffer: GpuBuffer,
    /// Of each slot, whether its frame wrote them.
    written: [FrameSync.frames_in_flight]bool = @splat(false),
};

gpa: std.mem.Allocator,
programs: ComputePrograms(Entry, Constants) = .{ .spirv = &shaders.particle_simulate, .name = "particles" },
kinds: ParticleKinds,
bursts: ParticleBursts,
weather: RunningWeather = .{},
collisions: ParticleCollisions,
/// See `Renderer.setParticlesMax`.
alive_max: u32 = particles_max_default,
/// Made with the first frame showing particles.
storage: ?Storage = null,
readback: ?Readback = null,
retired: RetiredBuffers = .{},
/// This frame's; null records nothing.
prepared: ?Prepared = null,
/// As of the last frame read back.
counts: ParticleCounts = .{},
/// Set once particles were found out of order, which debug builds look for.
warned_misordered: bool = false,

pub fn init(gpa: std.mem.Allocator) ParticlePool {
    return .{ .gpa = gpa, .kinds = .init(gpa), .bursts = .init(gpa), .collisions = .init(gpa) };
}

pub fn deinit(pool: *ParticlePool, context: *const Context, allocator: *GpuAllocator) void {
    pool.retired.deinit(pool.gpa, context, allocator);
    if (pool.storage) |*storage| storage.buffer.deinit(context, allocator);
    if (pool.readback) |*readback| readback.buffer.deinit(context, allocator);
    pool.collisions.deinit(context, allocator);
    pool.programs.deinit(&context.device);
    pool.bursts.deinit();
    pool.kinds.deinit();
}

/// Has `burst` born with the next frame showing particles; see `Renderer.playParticles`.
pub fn play(pool: *ParticlePool, burst: ParticleBurst) std.mem.Allocator.Error!void {
    std.debug.assert(burst.emitter.lifetime_seconds.min > 0);
    if (burst.emitter.collision) |collision| std.debug.assert(collision.bounce >= 0 and collision.bounce <= 1 and collision.friction >= 0 and collision.standoff >= 0);
    std.debug.assert(burst.emitter.streak_seconds >= 0 and burst.emitter.landed_growth >= 0);
    if (burst.emitter.fade) |fade| std.debug.assert(fade.reach > 0 and fade.exponent > 0);
    if (pool.alive_max == 0 or burst.emitter.count == 0) return;
    const kind = try pool.kinds.take(burst.emitter, pool.bursts.clock, pool.bursts.endOf(burst.emitter)) orelse return;
    try pool.bursts.play(burst, kind);
}

/// See `Renderer.setParticleLight`.
pub fn setLight(pool: *ParticlePool, baked: ?[3]f32) void {
    pool.kinds.baked_light = baked;
}

/// Has `weather` go on, moved if it did already; see `Renderer.setWeather`.
pub fn setWeather(pool: *ParticlePool, weather: Weather) std.mem.Allocator.Error!void {
    const emitters = weather.emitters[0..@min(weather.emitters.len, Weather.emitters_max)];
    var buffer: [Weather.emitters_max]u32 = undefined;
    const counts = Weather.counts(emitters, pool.alive_max, &buffer);
    const running = &pool.weather;
    pool.bursts.weather_center = weather.center;
    if (!running.isOf(emitters)) {
        pool.stopWeather(.ending);
    } else if (!std.mem.eql(u32, running.counts[0..running.len], counts)) {
        pool.stopWeather(.gone);
    }
    pool.kinds.moveWeather(weather.center, weather.wind);
    for (emitters[running.len..], counts[running.len..]) |emitter, count| {
        std.debug.assert(emitter.lifetime_seconds.min > 0 and emitter.start_radius.max > 0);
        const i = running.len;
        running.emitters[i] = emitter;
        running.counts[i] = count;
        running.kinds[i] = null;
        running.len += 1;
        if (count == 0) continue;
        const kind = try pool.kinds.takeWeather(emitter, .{ .course = .on, .center = weather.center, .wind = weather.wind }, pool.bursts.clock) orelse continue;
        var fewer = emitter;
        fewer.count = count;
        try pool.bursts.playWeather(.{ .emitter = fewer, .origin = weather.center, .seed = kind }, kind);
        running.kinds[i] = kind;
    }
}

fn stopWeather(pool: *ParticlePool, course: ParticleKinds.Weather.Course) void {
    const running = &pool.weather;
    for (running.kinds[0..running.len], running.emitters[0..running.len]) |taken, emitter| {
        const kind = taken orelse continue;
        pool.bursts.stopWeather(kind, course == .gone);
        // Not sooner for those gone at once, as the next frame may be long in coming.
        pool.kinds.endWeather(kind, course, pool.bursts.endOf(emitter));
    }
    running.len = 0;
}

/// Removes every particle; see `Renderer.clearParticles`.
pub fn clear(pool: *ParticlePool) void {
    pool.weather.len = 0;
    pool.bursts.clear();
    pool.kinds.clear();
    pool.counts = .{};
    if (pool.storage) |*storage| storage.needs_reset = true;
    if (pool.readback) |*readback| readback.written = @splat(false);
}

/// Frees what no frame in flight uses any more, and reads the counts of the
/// last frame of slot `slot`, whose fence was waited for, `submitted` frames in.
pub fn collect(pool: *ParticlePool, context: *const Context, allocator: *GpuAllocator, slot: usize, submitted: u64) void {
    pool.retired.collect(context, allocator, submitted);
    pool.collisions.retired.collect(context, allocator, submitted);
    const readback = &(pool.readback orelse return);
    if (!readback.written[slot]) return;
    readback.written[slot] = false;
    const bytes = readback.buffer.allocation.mapped.?[slot * @sizeOf(Counters) ..][0..@sizeOf(Counters)];
    const counters = std.mem.bytesToValue(Counters, bytes);
    pool.counts = .{ .alive = counters.alive, .visible = counters.visible, .dropped = counters.dropped };
    if (counters.misordered > 0 and !pool.warned_misordered) {
        log.err(.render, "{d} of {d} particles are drawn in the wrong order (logged once)", .{ counters.misordered, counters.visible });
        pool.warned_misordered = true;
    }
}

/// Adds the pipelines to `warm_up`.
pub fn warmUp(pool: *const ParticlePool, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    try pool.programs.warmUp(warm_up);
}

/// Readies what the frame about to be recorded, `submitted` frames in,
/// does to the particles, building what `warmUp` has not.
pub fn prepare(pool: *ParticlePool, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder, textures: *const Textures, arena: *FrameArena, submitted: u64) Error!void {
    pool.prepared = null;
    try pool.programs.ready(builder);
    try pool.readyStorage(context, allocator, submitted);
    if (pool.storage == null or pool.bursts.isIdle()) return;

    const kinds = try arena.alloc(pool.kinds.count() * @sizeOf(ParticleKinds.GpuKind));
    pool.kinds.write(@alignCast(std.mem.bytesAsSlice(ParticleKinds.GpuKind, kinds.bytes)), textures);
    const pending = pool.bursts.pending.items;
    const bursts = try arena.alloc(pending.len * @sizeOf(GpuBurst));
    const requested = writeBursts(&pool.bursts, @alignCast(std.mem.bytesAsSlice(GpuBurst, bursts.bytes)));
    pool.prepared = .{
        .kinds = kinds.address,
        .bursts = bursts.address,
        .world = if (pool.bursts.collide()) try pool.collisions.write(arena, &pool.bursts) else null,
        .burst_count = @intCast(pending.len),
        .requested = requested,
    };
}

/// What `prepare` readied; null when nothing is alive.
pub fn living(pool: *const ParticlePool) ?Living {
    const prepared = pool.prepared orelse return null;
    const storage = pool.storage.?;
    const address = storage.buffer.address;
    return .{
        .particles = address + storage.offsets.particles,
        .alive = address + storage.offsets.alive[1 - storage.current],
        .counters = address + storage.offsets.counters,
        .kinds = prepared.kinds,
        .world = prepared.world,
        .groups = storage.buffer.handle,
        .groups_offset = storage.offsets.alive_groups,
        .capacity = storage.capacity,
        .count_max = @min(pool.bursts.countMax(), storage.capacity),
        .is_sorted = pool.bursts.needOrder(),
    };
}

/// Forgets what was prepared, for a frame showing no particles; they catch up with the next that does.
pub fn skip(pool: *ParticlePool) void {
    pool.prepared = null;
}

/// Makes a pool with room for `alive_max`, in place of a smaller one, whose particles are lost.
fn readyStorage(pool: *ParticlePool, context: *const Context, allocator: *GpuAllocator, submitted: u64) Error!void {
    if (pool.alive_max == 0) return;
    const capacity = capacityFor(pool.alive_max);
    if (pool.storage) |storage| if (storage.capacity >= capacity) return;
    if (pool.readback == null) pool.readback = .{
        .buffer = try .init(context, allocator, FrameSync.frames_in_flight * @sizeOf(Counters), .host_visible, "particle counts"),
    };
    try pool.retired.reserve(pool.gpa, 1);
    const offsets: Offsets = .of(capacity);
    var buffer: GpuBuffer = try .init(context, allocator, offsets.size, .device_local, "particle");
    if (pool.storage) |old| {
        errdefer buffer.deinit(context, allocator);
        try pool.bursts.restartWeather();
        pool.retired.add(old.buffer, submitted);
    }
    pool.storage = .{ .buffer = buffer, .capacity = capacity, .offsets = offsets };
}

fn capacityFor(alive_max: u32) u32 {
    const wanted = std.math.clamp(alive_max, capacity_min, capacity_max);
    return @min(std.math.ceilPowerOfTwoAssert(u32, wanted), capacity_max);
}

/// Writes what waits in `bursts` into `out`; how many particles it asks for.
fn writeBursts(bursts: *const ParticleBursts, out: []GpuBurst) u32 {
    var requested: u32 = 0;
    for (bursts.pending.items, out) |pending, *gpu| {
        const emitter = pending.burst.emitter;
        const origin = pending.burst.origin;
        const velocity = pending.burst.velocity;
        gpu.* = .{
            .origin = .{ origin.x, origin.y, origin.z },
            .velocity = .{ velocity.x, velocity.y, velocity.z },
            .flatness = emitter.flatness,
            .first = requested,
            .count = emitter.count,
            .kind = pending.kind,
            .seed = pending.burst.seed,
            .seconds = bursts.secondsSincePlayed(pending),
            .lifetime = .{ emitter.lifetime_seconds.min, emitter.lifetime_seconds.max },
            .speed = .{ emitter.speed.min, emitter.speed.max },
            .start_radius = .{ emitter.start_radius.min, emitter.start_radius.max },
            .size_start = .{ emitter.size_start.min, emitter.size_start.max },
            .size_end = .{ emitter.size_end.min, emitter.size_end.max },
            .spin = .{ emitter.spin.min, emitter.spin.max },
        };
        // Bursts that start past the pool's end are never looked for.
        requested +|= emitter.count;
    }
    return requested;
}

/// Records what `prepare` readied, before anything of the frame reads the particles.
pub fn record(pool: *ParticlePool, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, timers: *GpuTimers) void {
    const prepared = pool.prepared orelse {
        // Those waiting to be shown move from where the shapes were when they last were.
        if (pool.bursts.isIdle()) pool.collisions.shapes.recorded(pool.bursts.clock);
        return;
    };
    const storage = &pool.storage.?;
    const buffer = storage.buffer;
    const offsets = storage.offsets;
    const before = storage.current;
    storage.current = 1 - before;
    const constants: Constants = .{
        .particles = buffer.address + offsets.particles,
        .dead = buffer.address + offsets.dead,
        .alive_before = buffer.address + offsets.alive[before],
        .alive = buffer.address + offsets.alive[storage.current],
        .counters = buffer.address + offsets.counters,
        .alive_groups = buffer.address + offsets.alive_groups,
        .kinds = prepared.kinds,
        .bursts = prepared.bursts,
        .world = prepared.world orelse 0,
        .burst_count = prepared.burst_count,
        .requested = prepared.requested,
        .alive_max = pool.alive_max,
        .capacity = storage.capacity,
        .seconds = pool.bursts.secondsSinceRecorded(),
    };
    // The last frame, on the same queue, is done drawing and counting them.
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .vertex_shader = true, .compute_shader = true, .draw_indirect = true, .all_transfer = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .compute_shader = true, .draw_indirect = true },
        .dst_access_mask = .{ .shader_storage_read = true, .shader_storage_write = true, .indirect_command_read = true },
    });
    if (storage.needs_reset) {
        pool.programs.dispatch(vkd, command_buffer, .reset, &constants, storage.capacity / group_size);
        barrier.betweenComputes(vkd, command_buffer);
        storage.needs_reset = false;
    }
    pool.programs.dispatchIndirect(vkd, command_buffer, if (prepared.world == null) .simulate else .simulateColliding, &constants, buffer.handle, offsets.alive_groups);
    barrier.betweenComputes(vkd, command_buffer);
    pool.programs.dispatch(vkd, command_buffer, .plan, &constants, 1);
    barrier.betweenComputes(vkd, command_buffer);
    if (prepared.requested > 0) {
        const born_most = @min(prepared.requested, storage.capacity);
        const groups = std.math.divCeil(u32, born_most, group_size) catch unreachable; // not by zero
        pool.programs.dispatch(vkd, command_buffer, if (prepared.world == null) .spawn else .spawnColliding, &constants, groups);
        barrier.betweenComputes(vkd, command_buffer);
    }
    pool.bursts.recorded();
    pool.collisions.shapes.recorded(pool.bursts.clock);
    timers.mark(vkd, command_buffer, "particles", "simulate");
}

/// Copies the frame's counts for `collect` to read once slot `slot` is done, after every pass that counts.
pub fn recordCounts(pool: *ParticlePool, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, slot: usize) void {
    if (pool.prepared == null) return;
    const storage = pool.storage.?;
    const readback = &pool.readback.?;
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .all_transfer = true },
        .dst_access_mask = .{ .transfer_read = true },
    });
    vkd.cmdCopyBuffer(command_buffer, storage.buffer.handle, readback.buffer.handle, &.{.{
        .src_offset = storage.offsets.counters,
        .dst_offset = slot * @sizeOf(Counters),
        .size = @sizeOf(Counters),
    }});
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .all_transfer = true },
        .src_access_mask = .{ .transfer_write = true },
        .dst_stage_mask = .{ .host = true },
        .dst_access_mask = .{ .host_read = true },
    });
    readback.written[slot] = true;
}

comptime {
    std.debug.assert(@sizeOf(State) == 48 and @sizeOf(GpuBurst) == 96 and @sizeOf(Counters) == 48);
    std.debug.assert(capacity_max <= ParticleSort.keys_max and capacity_max / group_size <= groups_max);
    std.debug.assert(@offsetOf(GpuBurst, "lifetime") == 32 and @offsetOf(Constants, "burst_count") == 72);
}

const testing = std.testing;

test "a pool has slots enough, within bounds, and in whole blocks of the sort" {
    try testing.expectEqual(capacity_min, capacityFor(1));
    try testing.expectEqual(16384, capacityFor(16384));
    try testing.expectEqual(32768, capacityFor(16385));
    try testing.expectEqual(capacity_max, capacityFor(std.math.maxInt(u32)));
    try testing.expect(capacityFor(particles_limit) >= particles_limit);
    for ([_]u32{ 1, 100_000, particles_limit, std.math.maxInt(u32) }) |alive_max| try testing.expectEqual(0, capacityFor(alive_max) % ParticleSort.block_keys);
}

test "bursts line up behind each other, however many particles they ask for" {
    var bursts: ParticleBursts = .init(testing.allocator);
    defer bursts.deinit();
    const counts = [_]u32{ 5, 1, std.math.maxInt(u32), 3 };
    for (counts, 0..) |count, i| {
        try bursts.play(.{
            .emitter = .{ .count = count, .texture = null, .blend = .alpha, .lifetime_seconds = .exactly(9), .size_start = .exactly(1), .size_end = .exactly(1), .color_start = @splat(1), .color_end = @splat(1) },
            .origin = .{ .x = 0, .y = 0, .z = 0 },
            .seed = 0,
        }, @intCast(i));
        bursts.step(0.5);
    }
    var gpu: [counts.len]GpuBurst = undefined;
    try testing.expectEqual(std.math.maxInt(u32), writeBursts(&bursts, &gpu));
    for ([_]u32{ 0, 5, 6, std.math.maxInt(u32) }, gpu) |first, burst| try testing.expectEqual(first, burst.first);
    try testing.expectApproxEqAbs(2, gpu[0].seconds, 1e-6);
    try testing.expectApproxEqAbs(0.5, gpu[3].seconds, 1e-6);
}
