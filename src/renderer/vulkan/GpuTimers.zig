//! GPU timestamps around each part of a frame's command buffer. Results
//! are read after the frame slot's fence wait, so reading never stalls.
//! Devices without timestamps on the graphics queue simply report nothing.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const FrameSync = @import("FrameSync.zig");
const GpuCheckpoints = @import("GpuCheckpoints.zig");

const log = core.log;
const Probe = core.FrameProfile.Probe;

/// Owns one query pool; free with `deinit` once the GPU is idle. Main thread only.
pub const GpuTimers = @This();

/// The most parts of a frame that are timed; later ones are not.
const parts_max = 128;
const queries_per_slot = parts_max + 1;

/// A timed part of a frame, named for the profile.
const Part = struct {
    label: []const u8,
    part: []const u8,
};

/// One frame slot's recording state.
const Slot = struct {
    /// Timestamps written so far in the slot's command buffer, the first at its start.
    written: u32 = 0,
    parts: [parts_max]Part = undefined,
};

/// Null on a device without timestamps.
pool: ?vk.QueryPool = null,
valid_bits: u32 = 0,
ns_per_tick: f64 = 0,
slots: [FrameSync.frames_in_flight]Slot = @splat(.{}),
/// The slot being recorded; null while timestamps are off for this frame.
recording: ?u32 = null,
/// Marked at the same places, also while timestamps are off.
checkpoints: GpuCheckpoints = .{},

/// Creates the query pool on the graphics queue. Failing to is logged and
/// leaves the timers reporting nothing, since a profiler must not stop the game.
pub fn init(gpa: std.mem.Allocator, context: *const Context) GpuTimers {
    var timers = withPool(gpa, context);
    timers.checkpoints.available = context.gpu.checkpoints;
    return timers;
}

fn withPool(gpa: std.mem.Allocator, context: *const Context) GpuTimers {
    const gpu = &context.gpu;
    const families = context.instance.api().getPhysicalDeviceQueueFamilyPropertiesAlloc(gpu.handle, gpa) catch {
        log.warn(.render, "out of memory checking for GPU timestamps; GPU times are off", .{});
        return .{};
    };
    defer gpa.free(families);
    const valid_bits = families[gpu.queues.graphics].timestamp_valid_bits;
    if (valid_bits == 0) {
        log.info(.render, "this GPU's graphics queue has no timestamps; GPU times are off", .{});
        return .{};
    }
    const pool = context.device.api().createQueryPool(&.{
        .query_type = .timestamp,
        .query_count = FrameSync.frames_in_flight * queries_per_slot,
    }, null) catch |err| {
        log.warn(.render, "creating the GPU timestamp pool failed: {t}; GPU times are off", .{err});
        return .{};
    };
    return .{ .pool = pool, .valid_bits = valid_bits, .ns_per_tick = gpu.properties.limits.timestamp_period };
}

/// Destroys the pool. The GPU must be idle.
pub fn deinit(timers: *GpuTimers, context: *const Context) void {
    if (timers.pool) |pool| context.device.api().destroyQueryPool(pool, null);
}

/// Adds the times of `slot`'s last recorded frame to `probe`. Call after
/// the wait on the slot's fence.
pub fn collect(timers: *GpuTimers, context: *const Context, slot: u32, probe: Probe) void {
    const pool = timers.pool orelse return;
    const state = &timers.slots[slot];
    const written = state.written;
    state.written = 0;
    if (written < 2) return;
    var ticks: [queries_per_slot]u64 = undefined;
    const result = context.device.api().getQueryPoolResults(pool, firstQuery(slot), written, written * @sizeOf(u64), &ticks, @sizeOf(u64), .{ .@"64" = true }) catch |err| {
        log.warn(.render, "reading GPU timestamps failed: {t}", .{err});
        return;
    };
    if (result != .success) return;
    for (state.parts[0 .. written - 1], 1..) |part, i| {
        probe.addGpu(part.label, part.part, elapsedNs(ticks[i - 1], ticks[i], timers.valid_bits, timers.ns_per_tick));
    }
}

/// Prepares `slot`'s queries in `command_buffer`, outside any rendering, and
/// starts timing. With `enabled` false the frame's marks do nothing.
pub fn begin(timers: *GpuTimers, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, slot: u32, enabled: bool) void {
    timers.checkpoints.begin(slot);
    const pool = timers.pool orelse return;
    timers.slots[slot].written = 0;
    timers.recording = if (enabled) slot else null;
    if (!enabled) return;
    vkd.cmdResetQueryPool(command_buffer, pool, firstQuery(slot), queries_per_slot);
    timers.writeTimestamp(vkd, command_buffer, slot);
}

/// Ends a part of the frame, which started where the last one ended. `label`
/// and `part` are kept; see `FrameProfile.GpuPass`.
pub fn mark(timers: *GpuTimers, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, label: []const u8, part: []const u8) void {
    timers.checkpoints.mark(vkd, command_buffer, label, part);
    const slot = timers.recording orelse return;
    const state = &timers.slots[slot];
    if (state.written == queries_per_slot) return;
    state.parts[state.written - 1] = .{ .label = label, .part = part };
    timers.writeTimestamp(vkd, command_buffer, slot);
}

fn writeTimestamp(timers: *GpuTimers, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, slot: u32) void {
    const state = &timers.slots[slot];
    vkd.cmdWriteTimestamp2(command_buffer, .{ .all_commands = true }, timers.pool.?, firstQuery(slot) + state.written);
    state.written += 1;
}

fn firstQuery(slot: u32) u32 {
    return slot * queries_per_slot;
}

/// Nanoseconds from timestamp `from` to `to`, which wrap at `valid_bits`.
fn elapsedNs(from: u64, to: u64, valid_bits: u32, ns_per_tick: f64) u64 {
    const mask = if (valid_bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(valid_bits)) - 1;
    return @intFromFloat(@as(f64, @floatFromInt((to -% from) & mask)) * ns_per_tick);
}

test "elapsed time scales ticks by the timestamp period" {
    try std.testing.expectEqual(50, elapsedNs(100, 120, 64, 2.5));
}

test "elapsed time survives the counter wrapping at its valid bits" {
    try std.testing.expectEqual(16, elapsedNs(0xFFFF_FFF8, 8, 32, 1));
    try std.testing.expectEqual(16, elapsedNs(std.math.maxInt(u64) - 7, 8, 64, 1));
}
