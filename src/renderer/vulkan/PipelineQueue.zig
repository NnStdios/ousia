//! Which pipelines are to be built ahead, each once, and which may be built
//! at the same time. Knows nothing of threads or the GPU.

const std = @import("std");
const ComputePipeline = @import("ComputePipeline.zig");
const Device = @import("Device.zig");
const Pipeline = @import("Pipeline.zig");
const WarmUpProgress = @import("../WarmUpProgress.zig");

/// Not thread-safe; its owner locks. Free with `deinit`.
pub const PipelineQueue = @This();

/// What to build, of either kind.
pub const Desc = union(enum) {
    graphics: Pipeline.Desc,
    compute: ComputePipeline.Desc,
};

/// What was built from the `Desc` of the same kind.
pub const Built = union(enum) {
    graphics: Pipeline,
    compute: ComputePipeline,

    pub fn deinit(built: *Built, device: *const Device) void {
        switch (built.*) {
            inline else => |*pipeline| pipeline.deinit(device),
        }
    }
};

const Job = struct {
    desc: Desc,
    state: enum { waiting, running, done, forgotten } = .waiting,
    /// Once done, until `takeBuilt`; null when it could not be built.
    built: ?Built = null,
};

/// Every pipeline asked for, so none is built twice.
jobs: std.ArrayList(Job) = .empty,
/// Where the jobs `progress` counts start.
counted_from: usize = 0,

pub fn deinit(queue: *PipelineQueue, gpa: std.mem.Allocator) void {
    queue.jobs.deinit(gpa);
}

/// Adds a pipeline unless it was asked for before. What `desc` points at must
/// stay valid until it is built or forgotten.
pub fn add(queue: *PipelineQueue, gpa: std.mem.Allocator, desc: Desc) std.mem.Allocator.Error!void {
    for (queue.jobs.items) |job| {
        if (job.state != .forgotten and std.meta.eql(job.desc, desc)) return;
    }
    if (queue.progress().isDone()) queue.startOver();
    try queue.jobs.append(gpa, .{ .desc = desc });
}

/// The next pipeline to build, which `finish` must follow. Null when there is
/// none, or only ones of code being built now: those wait for it, as a driver
/// reuses most of it for other targets and building both at once does it twice.
pub fn take(queue: *PipelineQueue) ?usize {
    for (queue.jobs.items, 0..) |*job, i| {
        if (job.state != .waiting or queue.isRunning(job.desc)) continue;
        job.state = .running;
        return i;
    }
    return null;
}

/// Marks what `take` gave as built, into `built`; null when that failed.
pub fn finish(queue: *PipelineQueue, index: usize, built: ?Built) void {
    queue.jobs.items[index].state = .done;
    queue.jobs.items[index].built = built;
}

/// Hands over what was built from `desc`, once; null when nothing was.
pub fn takeBuilt(queue: *PipelineQueue, desc: Desc) ?Built {
    for (queue.jobs.items) |*job| {
        if (job.built == null or !std.meta.eql(job.desc, desc)) continue;
        defer job.built = null;
        return job.built;
    }
    return null;
}

/// Has nothing build `desc` later, for one who is about to; false while it is being built.
pub fn withdraw(queue: *PipelineQueue, desc: Desc) bool {
    for (queue.jobs.items) |*job| {
        if (job.state != .waiting and job.state != .running) continue;
        if (!std.meta.eql(job.desc, desc)) continue;
        if (job.state == .running) return false;
        job.state = .forgotten;
    }
    return true;
}

/// Hands over a pipeline of a forgotten job, to be freed; null when none is left.
pub fn takeForgotten(queue: *PipelineQueue) ?Built {
    for (queue.jobs.items) |*job| {
        if (job.state != .forgotten or job.built == null) continue;
        defer job.built = null;
        return job.built;
    }
    return null;
}

/// Whether anything is left for `take`, now or later.
pub fn hasWaiting(queue: *const PipelineQueue) bool {
    for (queue.jobs.items) |job| if (job.state == .waiting) return true;
    return false;
}

/// Drops everything not being built yet.
pub fn dropWaiting(queue: *PipelineQueue) void {
    for (queue.jobs.items) |*job| {
        if (job.state == .waiting) job.state = .forgotten;
    }
}

/// Forgets every pipeline using `fragment_spirv`; false while one is being built.
pub fn forget(queue: *PipelineQueue, fragment_spirv: []align(4) const u8) bool {
    var forgotten = true;
    for (queue.jobs.items) |*job| {
        const own = switch (job.desc) {
            .graphics => |desc| desc.fragment_spirv orelse continue,
            .compute => continue,
        };
        if (own.ptr != fragment_spirv.ptr) continue;
        if (job.state == .running) forgotten = false else job.state = .forgotten;
    }
    return forgotten;
}

pub fn progress(queue: *const PipelineQueue) WarmUpProgress {
    var result: WarmUpProgress = .{};
    for (queue.jobs.items[queue.counted_from..]) |job| {
        result.total += 1;
        if (job.state == .done or job.state == .forgotten) result.done += 1;
    }
    return result;
}

/// Counts from here, without keeping what was forgotten. Nothing may be running.
fn startOver(queue: *PipelineQueue) void {
    var kept: usize = 0;
    for (queue.jobs.items) |job| {
        if (job.state == .forgotten) continue;
        queue.jobs.items[kept] = job;
        kept += 1;
    }
    queue.jobs.shrinkRetainingCapacity(kept);
    queue.counted_from = kept;
}

fn isRunning(queue: *const PipelineQueue, desc: Desc) bool {
    for (queue.jobs.items) |job| {
        if (job.state == .running and sameCode(job.desc, desc)) return true;
    }
    return false;
}

fn sameCode(a: Desc, b: Desc) bool {
    // A compute pipeline has no target, so its code is asked for only once.
    if (a != .graphics or b != .graphics) return false;
    return sameStages(a.graphics, b.graphics);
}

fn sameStages(a: Pipeline.Desc, b: Pipeline.Desc) bool {
    return a.spirv.ptr == b.spirv.ptr and a.sun_shadows == b.sun_shadows and std.meta.eql(a.fragment_spirv, b.fragment_spirv) and
        (a.raising == null) == (b.raising == null) and std.mem.eql(u8, a.vertex_entry, b.vertex_entry) and
        std.mem.eql(u8, a.fragment_entry orelse "", b.fragment_entry orelse "");
}

const test_codes: [3][4]u8 align(4) = .{ @splat(0), @splat(1), @splat(2) };

fn testDesc(code: usize, format: @FieldType(Pipeline.Desc, "color_format")) Desc {
    return .{ .graphics = .{
        .spirv = &test_codes[0],
        .fragment_spirv = @alignCast(&test_codes[code]),
        .vertex_entry = "vertexMain",
        .fragment_entry = "fragmentMain",
        .color_format = format,
        .name = "test",
    } };
}

const test_pipeline: Built = .{ .graphics = .{ .handle = .null, .layout = .null } };

test "what was built is handed over once, to who asks for the same" {
    const gpa = std.testing.allocator;
    var queue: PipelineQueue = .{};
    defer queue.deinit(gpa);
    try queue.add(gpa, testDesc(1, .r8_unorm));
    try std.testing.expectEqual(null, queue.takeBuilt(testDesc(1, .r8_unorm)));
    queue.finish(queue.take().?, test_pipeline);
    try std.testing.expectEqual(null, queue.takeBuilt(testDesc(2, .r8_unorm)));
    try std.testing.expectEqual(test_pipeline, queue.takeBuilt(testDesc(1, .r8_unorm)));
    try std.testing.expectEqual(null, queue.takeBuilt(testDesc(1, .r8_unorm)));
}

test "one wanted at once is waited for while it is being built, and else not built again" {
    const gpa = std.testing.allocator;
    var queue: PipelineQueue = .{};
    defer queue.deinit(gpa);
    try std.testing.expect(queue.withdraw(testDesc(1, .r8_unorm)));
    try queue.add(gpa, testDesc(1, .r8_unorm));
    try queue.add(gpa, testDesc(2, .r8_unorm));
    const running = queue.take().?;
    try std.testing.expect(!queue.withdraw(testDesc(1, .r8_unorm)));
    try std.testing.expect(queue.withdraw(testDesc(2, .r8_unorm)));
    try std.testing.expectEqual(null, queue.take());
    queue.finish(running, test_pipeline);
    try std.testing.expect(queue.withdraw(testDesc(1, .r8_unorm)));
    try std.testing.expectEqual(test_pipeline, queue.takeBuilt(testDesc(1, .r8_unorm)));
    try std.testing.expect(queue.progress().isDone());
}

test "a pipeline is asked for once, even after it was built" {
    const gpa = std.testing.allocator;
    var queue: PipelineQueue = .{};
    defer queue.deinit(gpa);
    try queue.add(gpa, testDesc(1, .r8_unorm));
    try queue.add(gpa, testDesc(1, .r8_unorm));
    try std.testing.expectEqual(WarmUpProgress{ .done = 0, .total = 1 }, queue.progress());
    queue.finish(queue.take().?, null);
    try queue.add(gpa, testDesc(1, .r8_unorm));
    try std.testing.expect(queue.progress().isDone());
    try std.testing.expectEqual(null, queue.take());
}

test "code being built is not built for another target at the same time" {
    const gpa = std.testing.allocator;
    var queue: PipelineQueue = .{};
    defer queue.deinit(gpa);
    try queue.add(gpa, testDesc(1, .r8_unorm));
    try queue.add(gpa, testDesc(1, .r8g8b8a8_srgb));
    try queue.add(gpa, testDesc(2, .r8_unorm));
    const first = queue.take().?;
    try std.testing.expectEqual(2, queue.take());
    try std.testing.expectEqual(null, queue.take());
    try std.testing.expect(queue.hasWaiting());
    queue.finish(first, null);
    try std.testing.expectEqual(1, queue.take());
    try std.testing.expect(!queue.hasWaiting());
}

test "a destroyed shader is forgotten once nothing builds it, and can be asked for again" {
    const gpa = std.testing.allocator;
    var queue: PipelineQueue = .{};
    defer queue.deinit(gpa);
    try queue.add(gpa, testDesc(1, .r8_unorm));
    try queue.add(gpa, testDesc(1, .r8g8b8a8_srgb));
    const running = queue.take().?;
    const spirv = testDesc(1, .r8_unorm).graphics.fragment_spirv.?;
    try std.testing.expect(!queue.forget(spirv));
    try std.testing.expect(!queue.hasWaiting());
    queue.finish(running, test_pipeline);
    try std.testing.expect(queue.forget(spirv));
    try std.testing.expectEqual(test_pipeline, queue.takeForgotten());
    try std.testing.expectEqual(null, queue.takeForgotten());
    try std.testing.expect(queue.progress().isDone());
    try queue.add(gpa, testDesc(1, .r8_unorm));
    try std.testing.expectEqual(0, queue.take());
}

test "progress starts over with the next warm-up" {
    const gpa = std.testing.allocator;
    var queue: PipelineQueue = .{};
    defer queue.deinit(gpa);
    try queue.add(gpa, testDesc(1, .r8_unorm));
    queue.finish(queue.take().?, null);
    try queue.add(gpa, testDesc(2, .r8_unorm));
    try std.testing.expectEqual(WarmUpProgress{ .done = 0, .total = 1 }, queue.progress());
    try queue.add(gpa, testDesc(0, .r8_unorm));
    queue.finish(queue.take().?, null);
    try std.testing.expectEqual(0.5, queue.progress().fraction());
    queue.dropWaiting();
    try std.testing.expect(queue.progress().isDone());
}
