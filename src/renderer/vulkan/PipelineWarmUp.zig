//! Builds pipelines on threads of its own before they are drawn with, and
//! keeps them until they are, so that the first frame drawing with many does
//! not wait to build them from the pipeline cache.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const ComputePipeline = @import("ComputePipeline.zig");
const Device = @import("Device.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineQueue = @import("PipelineQueue.zig");
const WarmUpProgress = @import("../WarmUpProgress.zig");

const log = core.log;

/// Must not move once `start` was called. Main thread only; free with
/// `deinit` before the cache and the device.
pub const PipelineWarmUp = @This();

/// More would mostly wait for the few slowest pipelines.
const workers_max = 8;

/// Must be thread-safe.
gpa: std.mem.Allocator,
io: std.Io,
device: *const Device,
cache: vk.PipelineCache,
mutex: std.Io.Mutex = .init,
/// Signalled whenever a pipeline was built.
built: std.Io.Condition = .init,
/// Guarded by `mutex`.
queue: PipelineQueue = .{},
workers: [workers_max]Worker = @splat(.{}),
/// Workers with work; guarded by `mutex`.
active: u32 = 0,
started: std.Io.Timestamp = undefined,

const Worker = struct {
    /// Null until spawned and once joined.
    thread: ?std.Thread = null,
    /// It takes from the queue; guarded by `mutex`.
    active: bool = false,
};

/// Drops what waits, lets what is being built finish, and frees what was
/// built and never drawn with.
pub fn deinit(warm_up: *PipelineWarmUp) void {
    warm_up.mutex.lockUncancelable(warm_up.io);
    warm_up.queue.dropWaiting();
    warm_up.mutex.unlock(warm_up.io);
    for (&warm_up.workers) |*worker| if (worker.thread) |thread| thread.join();
    for (warm_up.queue.jobs.items) |*job| if (job.built) |*pipeline| pipeline.deinit(warm_up.device);
    warm_up.queue.deinit(warm_up.gpa);
}

/// Adds a pipeline for the next `start`, unless it was added before.
pub fn add(warm_up: *PipelineWarmUp, desc: PipelineQueue.Desc) std.mem.Allocator.Error!void {
    warm_up.mutex.lockUncancelable(warm_up.io);
    defer warm_up.mutex.unlock(warm_up.io);
    try warm_up.queue.add(warm_up.gpa, desc);
}

/// Builds what was added in the background.
pub fn start(warm_up: *PipelineWarmUp) void {
    const left = warm_up.progress();
    if (left.isDone()) return;
    // No worker reads it before the last pipeline is built.
    if (left.done == 0) warm_up.started = .now(warm_up.io, .awake);
    const wanted = @min(left.total - left.done, workerCount());
    for (warm_up.workers[0..wanted]) |*worker| {
        if (!warm_up.claim(worker)) continue;
        if (worker.thread) |finished| finished.join();
        worker.thread = std.Thread.spawn(.{}, work, .{ warm_up, worker }) catch |err| {
            log.warn(.render, "cannot start a thread to compile shaders ahead: {t}", .{err});
            worker.thread = null;
            return warm_up.giveUp(worker);
        };
    }
}

/// Counts `worker` as active before it runs; false if it already is.
fn claim(warm_up: *PipelineWarmUp, worker: *Worker) bool {
    warm_up.mutex.lockUncancelable(warm_up.io);
    defer warm_up.mutex.unlock(warm_up.io);
    if (worker.active) return false;
    worker.active = true;
    warm_up.active += 1;
    return true;
}

/// Takes back `claim`, and drops the work if nothing is left to do it.
fn giveUp(warm_up: *PipelineWarmUp, worker: *Worker) void {
    warm_up.mutex.lockUncancelable(warm_up.io);
    defer warm_up.mutex.unlock(warm_up.io);
    worker.active = false;
    warm_up.active -= 1;
    if (warm_up.active == 0) warm_up.queue.dropWaiting();
}

/// Forgets every pipeline using `fragment_spirv`, waiting for one being built.
pub fn forget(warm_up: *PipelineWarmUp, fragment_spirv: []align(4) const u8) void {
    warm_up.mutex.lockUncancelable(warm_up.io);
    defer warm_up.mutex.unlock(warm_up.io);
    while (!warm_up.queue.forget(fragment_spirv)) warm_up.built.waitUncancelable(warm_up.io, &warm_up.mutex);
    while (warm_up.queue.takeForgotten()) |unused| {
        var pipeline = unused;
        pipeline.deinit(warm_up.device);
    }
}

/// Hands over the pipeline built from `desc`, which the caller then owns,
/// waiting for it if it is being built. Null when the caller is to build it,
/// which nothing in the background then does too.
pub fn takeNow(warm_up: *PipelineWarmUp, desc: PipelineQueue.Desc) ?PipelineQueue.Built {
    warm_up.mutex.lockUncancelable(warm_up.io);
    defer warm_up.mutex.unlock(warm_up.io);
    while (!warm_up.queue.withdraw(desc)) warm_up.built.waitUncancelable(warm_up.io, &warm_up.mutex);
    return warm_up.queue.takeBuilt(desc);
}

/// Hands over the pipeline built from `desc`, which the caller then owns;
/// null when it was not built, or was handed over before.
fn takeBuilt(warm_up: *PipelineWarmUp, desc: PipelineQueue.Desc) ?PipelineQueue.Built {
    warm_up.mutex.lockUncancelable(warm_up.io);
    defer warm_up.mutex.unlock(warm_up.io);
    return warm_up.queue.takeBuilt(desc);
}

/// As `takeBuilt`, and builds it in the background if it was not asked for before.
pub fn takeOrStart(warm_up: *PipelineWarmUp, desc: PipelineQueue.Desc) std.mem.Allocator.Error!?PipelineQueue.Built {
    if (warm_up.takeBuilt(desc)) |built| return built;
    try warm_up.add(desc);
    warm_up.start();
    return null;
}

pub fn progress(warm_up: *PipelineWarmUp) WarmUpProgress {
    warm_up.mutex.lockUncancelable(warm_up.io);
    defer warm_up.mutex.unlock(warm_up.io);
    return warm_up.queue.progress();
}

/// Half the cores, so the game's own threads keep theirs.
fn workerCount() u32 {
    const cores = std.Thread.getCpuCount() catch 2;
    return @intCast(std.math.clamp(cores / 2, 1, workers_max));
}

fn work(warm_up: *PipelineWarmUp, worker: *Worker) void {
    warm_up.mutex.lockUncancelable(warm_up.io);
    defer warm_up.mutex.unlock(warm_up.io);
    while (warm_up.queue.hasWaiting()) {
        const index = warm_up.queue.take() orelse {
            warm_up.built.waitUncancelable(warm_up.io, &warm_up.mutex);
            continue;
        };
        const desc = warm_up.queue.jobs.items[index].desc;
        warm_up.mutex.unlock(warm_up.io);
        const pipeline = warm_up.build(desc);
        warm_up.mutex.lockUncancelable(warm_up.io);
        warm_up.queue.finish(index, pipeline);
        warm_up.built.broadcast(warm_up.io);
        const now = warm_up.queue.progress();
        if (now.isDone()) log.info(.render, "{d} pipelines ready after {d:.1} ms", .{ now.total, msSince(warm_up.io, warm_up.started) });
    }
    worker.active = false;
    warm_up.active -= 1;
}

fn build(warm_up: *PipelineWarmUp, desc: PipelineQueue.Desc) ?PipelineQueue.Built {
    // A failure was logged, and drawing with it fails and is handled there.
    return switch (desc) {
        .graphics => |graphics| .{ .graphics = Pipeline.init(warm_up.gpa, warm_up.device, warm_up.cache, graphics) catch return null },
        .compute => |compute| .{ .compute = ComputePipeline.init(warm_up.gpa, warm_up.device, warm_up.cache, compute) catch return null },
    };
}

fn msSince(io: std.Io, from: std.Io.Timestamp) f64 {
    const ns: f64 = @floatFromInt(from.durationTo(.now(io, .awake)).nanoseconds);
    return ns / std.time.ns_per_ms;
}
