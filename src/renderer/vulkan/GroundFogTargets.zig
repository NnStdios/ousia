//! The images ground fog is worked out in at half the pixels each way, one
//! set per size of target, made when a scene first shows fog so and freed
//! once none did for a few frames.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const PassImage = @import("PassImage.zig");
const Textures = @import("Textures.zig");

const log = core.log;

/// Owns the images; free with `deinit` once the GPU is done with them. Main thread only.
pub const GroundFogTargets = @This();

pub const Error = PassImage.Error;

/// What the fog adds, and in alpha what gets through it.
pub const fog_format: vk.Format = .r16g16b16a16_sfloat;
/// The depth, as the scene stores it, the fog is in front of.
pub const depth_format: vk.Format = .r32_sfloat;

/// Enough that a set missing from a frame or two is not made again.
const unused_frames_max = 8;
/// As many sizes of target as have descriptors.
const sets_max = Textures.ground_fog_half_images_max / images_per_set;
const images_per_set = 2;

pub const Set = struct {
    /// Of the target the fog is for.
    full: vk.Extent2D,
    /// Of the images, `halfOf` that.
    extent: vk.Extent2D,
    fog: PassImage,
    depth: PassImage,
    /// Frames submitted when it was last used.
    used_at: u64,
};

sets: [sets_max]?Set = @splat(null),
warned_full: bool = false,

/// Frees every image. The GPU must be done with them.
pub fn deinit(targets: *GroundFogTargets, context: *const Context, allocator: *GpuAllocator) void {
    for (&targets.sets) |*place| if (place.*) |*set| destroy(context, allocator, set);
}

/// Half of `full` each way, rounded up.
pub fn halfOf(full: vk.Extent2D) vk.Extent2D {
    return .{ .width = (full.width + 1) / 2, .height = (full.height + 1) / 2 };
}

/// The set for targets of `full` pixels, made if there is none; null when
/// too many sizes are in use at once. Call after waiting for the fence of
/// the frame about to record, `submitted` frames in.
pub fn get(targets: *GroundFogTargets, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, full: vk.Extent2D, submitted: u64) Error!?*Set {
    for (&targets.sets) |*place| if (place.*) |*set| if (std.meta.eql(set.full, full)) {
        set.used_at = submitted;
        return set;
    };
    // A window being resized wants a new size every frame, more than there are descriptors for.
    targets.freeUnusedFor(FrameSync.frames_in_flight, context, allocator, submitted);
    for (&targets.sets, 0..) |*place, i| {
        if (place.* != null) continue;
        const extent = halfOf(full);
        var fog = try create(context, allocator, textures, extent, fog_format, @intCast(i * images_per_set));
        errdefer fog.deinit(context, allocator);
        const depth = try create(context, allocator, textures, extent, depth_format, @intCast(i * images_per_set + 1));
        log.debug(.render, "half resolution ground fog images {d}x{d}", .{ extent.width, extent.height });
        place.* = .{ .full = full, .extent = extent, .fog = fog, .depth = depth, .used_at = submitted };
        return &place.*.?;
    }
    if (!targets.warned_full) log.warn(.render, "ground fog is drawn into too many sizes of target at once, so into some at full resolution (logged once)", .{});
    targets.warned_full = true;
    return null;
}

/// Frees the sets no frame used for a while, `submitted` frames in. Call
/// after waiting for the fence of the frame about to be recorded.
pub fn freeUnused(targets: *GroundFogTargets, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    targets.freeUnusedFor(unused_frames_max, context, allocator, submitted);
}

/// Frees the sets the last `frames` frames did not use, at least those in flight.
fn freeUnusedFor(targets: *GroundFogTargets, comptime frames: u64, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    comptime std.debug.assert(frames >= FrameSync.frames_in_flight);
    for (&targets.sets) |*place| if (place.*) |*set| {
        if (set.used_at + frames > submitted) continue;
        destroy(context, allocator, set);
        place.* = null;
    };
}

fn create(context: *const Context, allocator: *GpuAllocator, textures: *const Textures, extent: vk.Extent2D, format: vk.Format, slot: u32) Error!PassImage {
    const image: PassImage = try .init(context, allocator, .{
        .extent = extent,
        .format = format,
        .usage = .{ .color_attachment = true, .sampled = true },
        .slot = slot,
        .pass = "ground fog",
    });
    textures.writePassImage(context.device.api(), Textures.groundFogHalfDescriptor(slot), image.view, .shader_read_only_optimal);
    return image;
}

fn destroy(context: *const Context, allocator: *GpuAllocator, set: *Set) void {
    set.fog.deinit(context, allocator);
    set.depth.deinit(context, allocator);
}

test "half of an odd size still covers every pixel" {
    try std.testing.expectEqual(vk.Extent2D{ .width = 683, .height = 384 }, halfOf(.{ .width = 1365, .height = 768 }));
    try std.testing.expectEqual(vk.Extent2D{ .width = 1, .height = 1 }, halfOf(.{ .width = 1, .height = 1 }));
}
