//! Frames in flight: the CPU records frame N+1 while the GPU draws frame N.
//! Each frame slot has its own command buffer, a fence that says the GPU
//! is done with the slot, and a semaphore for the acquired image.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Device = @import("Device.zig");

const log = core.log;

/// Owns every slot's Vulkan objects; free with `deinit` once the GPU is
/// idle. Main thread only.
pub const FrameSync = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{FrameSyncCreateFailed};

/// Two lets the CPU work one frame ahead without adding visible latency.
pub const frames_in_flight = 2;

/// One frame slot.
pub const Frame = struct {
    command_pool: vk.CommandPool,
    command_buffer: vk.CommandBuffer,
    /// Signalled once the acquired swapchain image may be drawn to.
    image_acquired: vk.Semaphore,
    /// Signalled when the GPU has finished this slot's last submission.
    done: vk.Fence,
};

frames: [frames_in_flight]Frame,
index: usize = 0,
/// Frames submitted so far; frame N uses slot `N % frames_in_flight`.
submitted: u64 = 0,

/// Creates every slot with its fence already signalled, so the first
/// wait on each returns at once.
pub fn init(device: *const Device, queue_family: u32) Error!FrameSync {
    var sync: FrameSync = .{ .frames = undefined };
    var created: usize = 0;
    errdefer for (sync.frames[0..created]) |*frame| destroyFrame(device, frame);
    for (&sync.frames) |*frame| {
        frame.* = createFrame(device, queue_family) catch |err| {
            log.err(.render, "creating frame resources failed: {t}", .{err});
            return error.FrameSyncCreateFailed;
        };
        created += 1;
    }
    return sync;
}

/// Destroys every slot. The GPU must be idle.
pub fn deinit(sync: *FrameSync, device: *const Device) void {
    for (&sync.frames) |*frame| destroyFrame(device, frame);
}

/// The slot to record into now.
pub fn current(sync: *FrameSync) *Frame {
    return &sync.frames[sync.index];
}

/// Moves to the next slot; call after submitting the current one.
pub fn advance(sync: *FrameSync) void {
    sync.index = (sync.index + 1) % frames_in_flight;
    sync.submitted += 1;
}

/// True once every frame that could use a resource destroyed when
/// `destroyed_at` frames were submitted has finished. Frames finish in
/// order, so after the wait for frame `submitted`'s slot every frame up to
/// `submitted - frames_in_flight` is done.
pub fn isRetired(destroyed_at: u64, submitted: u64) bool {
    return destroyed_at + frames_in_flight <= submitted + 1;
}

fn createFrame(device: *const Device, queue_family: u32) !Frame {
    const vkd = device.api();
    const command_pool = try vkd.createCommandPool(&.{
        .flags = .{ .transient = true },
        .queue_family_index = queue_family,
    }, null);
    errdefer vkd.destroyCommandPool(command_pool, null);
    var command_buffer: vk.CommandBuffer = undefined;
    try vkd.allocateCommandBuffers(&.{
        .command_pool = command_pool,
        .level = .primary,
        .command_buffer_count = 1,
    }, @ptrCast(&command_buffer));
    const image_acquired = try vkd.createSemaphore(&.{}, null);
    errdefer vkd.destroySemaphore(image_acquired, null);
    const done = try vkd.createFence(&.{ .flags = .{ .signaled = true } }, null);
    return .{
        .command_pool = command_pool,
        .command_buffer = command_buffer,
        .image_acquired = image_acquired,
        .done = done,
    };
}

fn destroyFrame(device: *const Device, frame: *Frame) void {
    const vkd = device.api();
    vkd.destroyFence(frame.done, null);
    vkd.destroySemaphore(frame.image_acquired, null);
    vkd.destroyCommandPool(frame.command_pool, null);
}

test "a resource destroyed at frame N retires only once the frames in flight are done" {
    try std.testing.expect(!isRetired(3, 3));
    try std.testing.expect(!isRetired(3, 3 + frames_in_flight - 2));
    try std.testing.expect(isRetired(3, 3 + frames_in_flight - 1));
    try std.testing.expect(isRetired(3, 100));
}
