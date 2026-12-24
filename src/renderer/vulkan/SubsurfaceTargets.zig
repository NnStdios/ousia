//! The images of surfaces scattering light inside, one set per size of
//! target. For spreading it: the light that entered them, what it leaves
//! with, their shape, and the light spread across the screen only. For light
//! through thin parts: their back faces. A set is made when the first such
//! surface is drawn into such a target, each part of it once it is wanted,
//! and freed once none was for some seconds, or sooner to make room for
//! another size.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const depth = @import("depth.zig");
const FrameSync = @import("FrameSync.zig");
const GlassTargets = @import("GlassTargets.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const PassImage = @import("PassImage.zig");
const Textures = @import("Textures.zig");

const log = core.log;

/// Owns the images; free with `deinit` once the GPU is done with them. Main thread only.
pub const SubsurfaceTargets = @This();

pub const Error = PassImage.Error || std.mem.Allocator.Error;

const light_format: vk.Format = .r16g16b16a16_sfloat;

/// Of `Spread.light`, `tint`, and `shape`, drawn into after the scene's colour,
/// in the order of `SplitOutput` in `shaders/subsurface_light.slang`.
pub const drawn_formats = [_]vk.Format{ light_format, .r8g8b8a8_srgb, .r32g32_sfloat };
/// Of `Spread.across`.
pub const across_format = light_format;

/// Some seconds, as making a set takes milliseconds, and a surface
/// that leaves the view often comes back.
const unused_frames_max = 1000;

/// What light is spread over the screen through.
pub const Spread = struct {
    light: PassImage,
    tint: PassImage,
    shape: PassImage,
    across: PassImage,
};

/// The nearest back faces.
pub const Back = struct {
    /// Of `GlassTargets.back_format`.
    faces: PassImage,
    depth: PassImage,
};

/// Which images of a set are wanted.
pub const Wanted = struct {
    spread: bool,
    back: bool,
};

/// The images for targets of one size.
pub const Set = struct {
    extent: vk.Extent2D,
    spread: ?Spread = null,
    back: ?Back = null,
    /// Frames submitted when it was last part of one.
    used_at: u64,
};

gpa: std.mem.Allocator,
sets: std.ArrayList(Set) = .empty,

pub fn init(gpa: std.mem.Allocator) SubsurfaceTargets {
    return .{ .gpa = gpa };
}

/// Frees every image. The GPU must be done with them.
pub fn deinit(targets: *SubsurfaceTargets, context: *const Context, allocator: *GpuAllocator) void {
    for (targets.sets.items) |*set| destroySet(context, allocator, set);
    targets.sets.deinit(targets.gpa);
}

/// The set for targets of `extent`, what is `wanted` of it made if it is the
/// first. Call after waiting for the fence of the frame about to record,
/// `submitted` frames in.
pub fn get(targets: *SubsurfaceTargets, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, extent: vk.Extent2D, wanted: Wanted, submitted: u64) Error!*Set {
    const set = targets.find(extent) orelse set: {
        // A window being resized wants a new size every frame, more than there are descriptors for.
        targets.freeUnusedFor(FrameSync.frames_in_flight, context, allocator, submitted);
        try targets.sets.append(targets.gpa, .{ .extent = extent, .used_at = submitted });
        break :set &targets.sets.items[targets.sets.items.len - 1];
    };
    set.used_at = submitted;
    if (wanted.spread and set.spread == null) {
        const color: vk.ImageUsageFlags = .{ .color_attachment = true, .sampled = true };
        const made = try targets.create(context, allocator, textures, extent, &.{
            .{ .format = drawn_formats[0], .usage = color },
            .{ .format = drawn_formats[1], .usage = color },
            .{ .format = drawn_formats[2], .usage = color },
            .{ .format = across_format, .usage = color },
        });
        set.spread = .{ .light = made[0], .tint = made[1], .shape = made[2], .across = made[3] };
    }
    if (wanted.back and set.back == null) {
        const made = try targets.create(context, allocator, textures, extent, &.{
            .{ .format = GlassTargets.back_format, .usage = .{ .color_attachment = true, .sampled = true } },
            .{ .format = depth.format, .usage = .{ .depth_stencil_attachment = true }, .aspect = .{ .depth = true } },
        });
        set.back = .{ .faces = made[0], .depth = made[1] };
    }
    return set;
}

fn find(targets: *const SubsurfaceTargets, extent: vk.Extent2D) ?*Set {
    for (targets.sets.items) |*set| if (std.meta.eql(set.extent, extent)) return set;
    return null;
}

/// Frees the sets no frame used for some seconds, `submitted` frames in. Call
/// after waiting for the fence of the frame about to be recorded.
pub fn freeUnused(targets: *SubsurfaceTargets, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    targets.freeUnusedFor(unused_frames_max, context, allocator, submitted);
}

/// Frees the sets the last `frames` frames did not use, at least those in flight.
fn freeUnusedFor(targets: *SubsurfaceTargets, comptime frames: u64, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    comptime std.debug.assert(frames >= FrameSync.frames_in_flight);
    var i: usize = 0;
    while (i < targets.sets.items.len) {
        const set = &targets.sets.items[i];
        if (set.used_at + frames > submitted) {
            i += 1;
            continue;
        }
        destroySet(context, allocator, set);
        _ = targets.sets.swapRemove(i);
    }
}

const Desc = struct {
    format: vk.Format,
    usage: vk.ImageUsageFlags,
    aspect: vk.ImageAspectFlags = .{ .color = true },
};

fn create(targets: *const SubsurfaceTargets, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, extent: vk.Extent2D, comptime descs: []const Desc) Error![descs.len]PassImage {
    const slots = targets.freeSlots(descs.len) orelse {
        log.err(.render, "subsurface: every subsurface image descriptor is in use", .{});
        return error.TargetCreateFailed;
    };
    var made: [descs.len]PassImage = undefined;
    var count: usize = 0;
    errdefer for (made[0..count]) |*image| image.deinit(context, allocator);
    for (&made, descs, slots) |*image, desc, slot| {
        image.* = try .init(context, allocator, .{
            .extent = extent,
            .format = desc.format,
            .usage = desc.usage,
            .aspect = desc.aspect,
            .slot = slot,
            .pass = "subsurface",
        });
        count += 1;
        if (desc.usage.sampled) textures.writePassImage(context.device.api(), Textures.subsurfaceDescriptor(slot), image.view, .shader_read_only_optimal);
    }
    log.debug(.render, "{d} subsurface images {d}x{d}", .{ descs.len, extent.width, extent.height });
    return made;
}

/// `count` free descriptor slots, or null when there are not enough.
fn freeSlots(targets: *const SubsurfaceTargets, comptime count: usize) ?[count]u32 {
    var used: std.StaticBitSet(Textures.subsurface_images_max) = .empty;
    for (targets.sets.items) |*set| {
        for (images(set)) |image| if (image) |made| used.set(made.slot);
    }
    var free: [count]u32 = undefined;
    var found: usize = 0;
    for (0..Textures.subsurface_images_max) |slot| {
        if (used.isSet(slot)) continue;
        free[found] = @intCast(slot);
        found += 1;
        if (found == free.len) return free;
    }
    return null;
}

/// Every image of `set`, null for those not made.
fn images(set: *Set) [6]?*PassImage {
    const spread = if (set.spread) |*made| made else null;
    const back = if (set.back) |*made| made else null;
    return .{
        if (spread) |made| &made.light else null,
        if (spread) |made| &made.tint else null,
        if (spread) |made| &made.shape else null,
        if (spread) |made| &made.across else null,
        if (back) |made| &made.faces else null,
        if (back) |made| &made.depth else null,
    };
}

fn destroySet(context: *const Context, allocator: *GpuAllocator, set: *Set) void {
    for (images(set)) |image| if (image) |made| made.deinit(context, allocator);
}
