//! Says which part of a frame the GPU hung in, when it does: the driver keeps
//! how far each queue got in markers put between them. Only NVIDIA's has
//! those; others say nothing.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const FrameSync = @import("FrameSync.zig");

const log = core.log;

/// Nothing to free. Main thread only.
pub const GpuCheckpoints = @This();

/// The most parts of a frame that are told apart.
const parts_max = 128;
/// The most markers the driver gives back.
const found_max = 16;

const Slot = struct {
    count: u32 = 0,
    parts: [parts_max][2][]const u8 = undefined,
};

/// Whether the device has them; see `PhysicalDevice.checkpoints`.
available: bool = false,
slots: [FrameSync.frames_in_flight]Slot = @splat(.{}),
slot: u32 = 0,

/// Starts the frame recorded in `slot`, whose last one the GPU is done with.
pub fn begin(checkpoints: *GpuCheckpoints, slot: u32) void {
    checkpoints.slot = slot;
    checkpoints.slots[slot].count = 0;
}

/// Marks the end of a part of the frame; `label` and `part` are kept.
pub fn mark(checkpoints: *GpuCheckpoints, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, label: []const u8, part: []const u8) void {
    const state = &checkpoints.slots[checkpoints.slot];
    if (!checkpoints.available or state.count == parts_max) return;
    state.parts[state.count] = .{ label, part };
    vkd.cmdSetCheckpointNV(command_buffer, @ptrFromInt(markerOf(checkpoints.slot, state.count)));
    state.count += 1;
}

/// Logs where the GPU was. Call only once the device is lost.
pub fn report(checkpoints: *const GpuCheckpoints, vkd: vk.DeviceProxy, queue: vk.Queue) void {
    if (!checkpoints.available) return;
    var found: [found_max]vk.CheckpointData2NV = @splat(.{ .stage = .{}, .p_checkpoint_marker = @ptrFromInt(1) });
    var count: u32 = found.len;
    vkd.getQueueCheckpointData2NV(queue, &count, &found);
    for (found[0..@min(count, found.len)]) |*data| {
        const passed, const next = checkpoints.around(@intFromPtr(data.p_checkpoint_marker)) orelse continue;
        log.err(.render, "the GPU stopped after '{s} {s}' and before the end of '{s} {s}' (stages 0x{x})", .{ passed[0], passed[1], next[0], next[1], data.stage.toInt() });
    }
}

/// Never 0, which would be no marker.
fn markerOf(slot: u32, index: u32) usize {
    return slot * parts_max + index + 1;
}

/// The part that ended at `marker` and the one after it.
fn around(checkpoints: *const GpuCheckpoints, marker: usize) ?[2][2][]const u8 {
    if (marker == 0 or marker > checkpoints.slots.len * parts_max) return null;
    const state = &checkpoints.slots[(marker - 1) / parts_max];
    const index = (marker - 1) % parts_max;
    if (index >= state.count) return null;
    return .{ state.parts[index], if (index + 1 < state.count) state.parts[index + 1] else .{ "frame", "end" } };
}

test "a marker says which part ended there and which came next, and nothing of a frame since recorded anew" {
    var checkpoints: GpuCheckpoints = .{};
    checkpoints.slots[1].count = 2;
    checkpoints.slots[1].parts[0] = .{ "scene", "world" };
    checkpoints.slots[1].parts[1] = .{ "scene", "sky" };
    const first = checkpoints.around(markerOf(1, 0)).?;
    try std.testing.expectEqualStrings("world", first[0][1]);
    try std.testing.expectEqualStrings("sky", first[1][1]);
    try std.testing.expectEqualStrings("end", checkpoints.around(markerOf(1, 1)).?[1][1]);
    try std.testing.expectEqual(null, checkpoints.around(markerOf(1, 2)));
    try std.testing.expectEqual(null, checkpoints.around(markerOf(0, 0)));
    try std.testing.expectEqual(null, checkpoints.around(0));
}
