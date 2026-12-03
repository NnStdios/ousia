//! The images glass reads, one set per size and format of target: a copy
//! of the scene behind the glass with smaller, blurrier levels, a copy of the
//! scene's depth, the glass's own back faces and their depth, and the depths
//! of two layers peeled from transparent things that need ordering per
//! pixel. A set is made when the first such thing is drawn into such a
//! target and freed once none was for a few frames.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const depth = @import("depth.zig");
const FrameSync = @import("FrameSync.zig");
const GlassChain = @import("GlassChain.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Targets = @import("Targets.zig");
const Textures = @import("Textures.zig");

const log = core.log;

/// Owns the images; free with `deinit` once the GPU is done with them. Main thread only.
pub const GlassTargets = @This();

pub const Error = error{TargetCreateFailed} || GlassChain.Error || GpuAllocator.Error || std.mem.Allocator.Error;

/// What back faces are drawn into: the depth target's value in red, and
/// the face's outward normal in green, as `encodeNormal` in `shaders/glass.slang` packs it.
pub const back_format: vk.Format = .r32g32_sfloat;

/// The most levels of the copy behind: the smallest blurs over 512 pixels.
const behind_levels_max = GlassChain.levels_max;

/// Images in a set.
const images_per_set = 6;
/// Enough that a set missing from a frame or two is not made again.
const unused_frames_max = 8;

/// One image of a set.
pub const Image = struct {
    handle: vk.Image,
    view: vk.ImageView,
    allocation: GpuAllocator.Allocation,
    /// Among the glass descriptors; see `Textures.glassDescriptor`.
    slot: u32,
    /// Of every level.
    state: Targets.State = .{},
};

/// The images glass reads in targets of one size and format.
pub const Set = struct {
    extent: vk.Extent2D,
    color_format: vk.Format,
    behind: Image,
    behind_depth: Image,
    back: Image,
    /// Keeps the nearest back face.
    back_depth: Image,
    /// Each layer is peeled into one while the last one peeled is read from the other.
    peel: [2]Image,
    behind_levels: u32,
    /// One view per level of `behind`, which `GlassChain` writes through `chain_set`.
    behind_level_views: [behind_levels_max]vk.ImageView,
    chain_set: vk.DescriptorSet,
    /// Frames submitted when it was last part of one.
    used_at: u64,
};

gpa: std.mem.Allocator,
sets: std.ArrayList(Set) = .empty,

pub fn init(gpa: std.mem.Allocator) GlassTargets {
    return .{ .gpa = gpa };
}

/// Frees every image. The GPU must be done with them.
pub fn deinit(targets: *GlassTargets, context: *const Context, allocator: *GpuAllocator, chain: *const GlassChain) void {
    for (targets.sets.items) |*set| destroySet(context, allocator, chain, set);
    targets.sets.deinit(targets.gpa);
}

/// The set for targets of `extent` and `color_format`, made if it is the
/// first. Call after waiting for the fence of the frame about to record,
/// `submitted` frames in.
pub fn get(targets: *GlassTargets, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, chain: *const GlassChain, extent: vk.Extent2D, color_format: vk.Format, submitted: u64) Error!*Set {
    for (targets.sets.items) |*set| {
        if (set.color_format == color_format and set.extent.width == extent.width and set.extent.height == extent.height) {
            set.used_at = submitted;
            return set;
        }
    }
    targets.freeUnused(context, allocator, chain, submitted);
    try targets.sets.ensureUnusedCapacity(targets.gpa, 1);
    const set = try targets.create(context, allocator, textures, chain, extent, color_format);
    targets.sets.appendAssumeCapacity(set);
    const added = &targets.sets.items[targets.sets.items.len - 1];
    added.used_at = submitted;
    return added;
}

fn freeUnused(targets: *GlassTargets, context: *const Context, allocator: *GpuAllocator, chain: *const GlassChain, submitted: u64) void {
    comptime std.debug.assert(unused_frames_max > FrameSync.frames_in_flight);
    var i: usize = 0;
    while (i < targets.sets.items.len) {
        const set = &targets.sets.items[i];
        if (set.used_at + unused_frames_max >= submitted) {
            i += 1;
            continue;
        }
        destroySet(context, allocator, chain, set);
        _ = targets.sets.swapRemove(i);
    }
}

/// How many levels a copy of `extent` has, down to one pixel or `behind_levels_max`.
pub fn levelCount(extent: vk.Extent2D) u32 {
    const longest = @max(extent.width, extent.height, 1);
    return @min(std.math.log2_int(u32, longest) + 1, behind_levels_max);
}

fn create(targets: *const GlassTargets, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, chain: *const GlassChain, extent: vk.Extent2D, color_format: vk.Format) Error!Set {
    const slots = targets.freeSlots() orelse {
        log.err(.render, "glass: every glass image descriptor is in use", .{});
        return error.TargetCreateFailed;
    };
    const levels = levelCount(extent);
    const sampled: vk.ImageUsageFlags = .{ .sampled = true };
    var behind = try createImage(context, allocator, extent, GlassChain.format, levels, sampled.merge(.{ .storage = true }), .{ .color = true }, slots[0]);
    errdefer destroyImage(context, allocator, &behind);
    var level_views: [behind_levels_max]vk.ImageView = @splat(.null);
    errdefer destroyViews(context, &level_views);
    for (level_views[0..levels], 0..) |*view, level| view.* = try createLevelView(context, behind.handle, @intCast(level));
    const vkd = context.device.api();
    const chain_set = try chain.allocSet(vkd, level_views[0..levels]);
    errdefer chain.freeSet(vkd, chain_set);
    var behind_depth = try createImage(context, allocator, extent, depth.format, 1, sampled.merge(.{ .transfer_dst = true }), .{ .depth = true }, slots[1]);
    errdefer destroyImage(context, allocator, &behind_depth);
    var back = try createImage(context, allocator, extent, back_format, 1, sampled.merge(.{ .color_attachment = true }), .{ .color = true }, slots[2]);
    errdefer destroyImage(context, allocator, &back);
    const depth_attachment = sampled.merge(.{ .depth_stencil_attachment = true });
    var back_depth = try createImage(context, allocator, extent, depth.format, 1, depth_attachment, .{ .depth = true }, slots[3]);
    errdefer destroyImage(context, allocator, &back_depth);
    var peel_first = try createImage(context, allocator, extent, depth.format, 1, depth_attachment, .{ .depth = true }, slots[4]);
    errdefer destroyImage(context, allocator, &peel_first);
    const peel_second = try createImage(context, allocator, extent, depth.format, 1, depth_attachment, .{ .depth = true }, slots[5]);
    var set: Set = .{
        .extent = extent,
        .color_format = color_format,
        .behind = behind,
        .behind_depth = behind_depth,
        .back = back,
        .back_depth = back_depth,
        .peel = .{ peel_first, peel_second },
        .behind_levels = levels,
        .behind_level_views = level_views,
        .chain_set = chain_set,
        .used_at = 0,
    };
    for (images(&set)) |image| {
        // `GlassChain` writes the copy behind while it is sampled in between, so it stays in one layout.
        const layout: vk.ImageLayout = if (image == &set.behind) .general else .shader_read_only_optimal;
        textures.writeGlass(vkd, image.slot, image.view, layout);
    }
    log.debug(.render, "glass images {d}x{d}", .{ extent.width, extent.height });
    return set;
}

/// A set's worth of free descriptor slots, or null when there are not enough.
fn freeSlots(targets: *const GlassTargets) ?[images_per_set]u32 {
    var used: std.StaticBitSet(Textures.glass_images_max) = .empty;
    for (targets.sets.items) |*set| {
        for (images(set)) |image| used.set(image.slot);
    }
    var free: [images_per_set]u32 = undefined;
    var found: usize = 0;
    for (0..Textures.glass_images_max) |slot| {
        if (used.isSet(slot)) continue;
        free[found] = @intCast(slot);
        found += 1;
        if (found == free.len) return free;
    }
    return null;
}

fn createImage(
    context: *const Context,
    allocator: *GpuAllocator,
    extent: vk.Extent2D,
    format: vk.Format,
    levels: u32,
    usage: vk.ImageUsageFlags,
    aspect: vk.ImageAspectFlags,
    slot: u32,
) Error!Image {
    const vkd = context.device.api();
    const handle = vkd.createImage(&.{
        .image_type = .@"2d",
        .format = format,
        .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
        .mip_levels = levels,
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        .usage = usage,
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null) catch |err| return failed("creating an image", err);
    errdefer vkd.destroyImage(handle, null);
    const allocation = try allocator.alloc(vkd.getImageMemoryRequirements(handle), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindImageMemory(handle, allocation.memory, allocation.offset) catch |err| return failed("binding its memory", err);
    const view = vkd.createImageView(&.{
        .image = handle,
        .view_type = .@"2d",
        .format = format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{ .aspect_mask = aspect, .base_mip_level = 0, .level_count = levels, .base_array_layer = 0, .layer_count = 1 },
    }, null) catch |err| return failed("creating its view", err);
    return .{ .handle = handle, .view = view, .allocation = allocation, .slot = slot };
}

/// Every image of `set`, a `*Set` or `*const Set`.
fn images(set: anytype) [images_per_set]@TypeOf(&set.behind) {
    return .{ &set.behind, &set.behind_depth, &set.back, &set.back_depth, &set.peel[0], &set.peel[1] };
}

fn destroySet(context: *const Context, allocator: *GpuAllocator, chain: *const GlassChain, set: *Set) void {
    chain.freeSet(context.device.api(), set.chain_set);
    destroyViews(context, &set.behind_level_views);
    for (images(set)) |image| destroyImage(context, allocator, image);
}

fn createLevelView(context: *const Context, image: vk.Image, level: u32) Error!vk.ImageView {
    return context.device.api().createImageView(&.{
        .image = image,
        .view_type = .@"2d",
        .format = GlassChain.format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{ .aspect_mask = .{ .color = true }, .base_mip_level = level, .level_count = 1, .base_array_layer = 0, .layer_count = 1 },
    }, null) catch |err| failed("creating a level's view", err);
}

fn destroyViews(context: *const Context, views: []const vk.ImageView) void {
    const vkd = context.device.api();
    for (views) |view| if (view != .null) vkd.destroyImageView(view, null);
}

fn destroyImage(context: *const Context, allocator: *GpuAllocator, image: *Image) void {
    const vkd = context.device.api();
    vkd.destroyImageView(image.view, null);
    vkd.destroyImage(image.handle, null);
    allocator.free(image.allocation);
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "glass: {s} failed: {t}", .{ what, err });
    return error.TargetCreateFailed;
}

test "the copy behind has levels down to a pixel, at most the most" {
    try std.testing.expectEqual(1, levelCount(.{ .width = 1, .height = 1 }));
    try std.testing.expectEqual(8, levelCount(.{ .width = 128, .height = 100 }));
    try std.testing.expectEqual(behind_levels_max, levelCount(.{ .width = 2560, .height = 1440 }));
}
