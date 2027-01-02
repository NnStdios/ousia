//! The images a frame's targets live in, made when a plan first asks for one
//! like it and freed once none has for a few frames, so a resize never waits
//! for the GPU. Each remembers how it was last used, across frames too, as
//! one set of images serves every frame in flight.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const frame_plan = @import("../frame_plan.zig");
const Frame = @import("../Frame.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const FrameSync = @import("FrameSync.zig");
const depth_format = @import("depth.zig").format;
const Textures = @import("Textures.zig");

const log = core.log;

/// Owns the images; free with `deinit` once the GPU is done with them. Main thread only.
pub const Targets = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{TargetCreateFailed} || GpuAllocator.Error;

/// Enough that an image missing from a frame or two is not made again.
const unused_frames_max = 8;

/// How an image is used, and what a later use must wait for.
pub const State = struct {
    stage: vk.PipelineStageFlags2 = .{},
    access: vk.AccessFlags2 = .{},
    layout: vk.ImageLayout = .undefined,
    writes: bool = false,

    pub const color: State = .{
        .stage = .{ .color_attachment_output = true },
        .access = .{ .color_attachment_read = true, .color_attachment_write = true },
        .layout = .color_attachment_optimal,
        .writes = true,
    };
    pub const depth: State = .{
        .stage = .{ .early_fragment_tests = true, .late_fragment_tests = true },
        .access = .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true },
        .layout = .depth_attachment_optimal,
        .writes = true,
    };
    /// Tested against and read by shaders at once, but not written.
    pub const depth_shared: State = .{
        .stage = .{ .early_fragment_tests = true, .late_fragment_tests = true, .fragment_shader = true },
        .access = .{ .depth_stencil_attachment_read = true, .shader_sampled_read = true },
        .layout = .read_only_optimal,
    };
    pub const sampled: State = .{
        .stage = .{ .fragment_shader = true },
        .access = .{ .shader_sampled_read = true },
        .layout = .read_only_optimal,
    };
    /// As `sampled`, by compute shaders.
    pub const computed_from: State = .{
        .stage = .{ .compute_shader = true },
        .access = .{ .shader_sampled_read = true },
        .layout = .read_only_optimal,
    };
    pub const copy_from: State = .{
        .stage = .{ .all_transfer = true },
        .access = .{ .transfer_read = true },
        .layout = .transfer_src_optimal,
    };
    pub const copy_to: State = .{
        .stage = .{ .all_transfer = true },
        .access = .{ .transfer_write = true },
        .layout = .transfer_dst_optimal,
        .writes = true,
    };
};

/// One target's image on the GPU.
pub const Image = struct {
    desc: frame_plan.ImageDesc,
    /// The pixel format `desc.format` stands for.
    format: vk.Format,
    handle: vk.Image,
    view: vk.ImageView,
    allocation: GpuAllocator.Allocation,
    /// Its slot among the target descriptors; see `Textures.targetDescriptor`.
    slot: u32,
    /// Whether shaders can read it through its descriptor.
    sampled: bool,
    state: State = .{},
    /// Frames submitted when it was last part of one.
    used_at: u64,

    pub fn extent(image: *const Image) vk.Extent2D {
        return .{ .width = image.desc.size.width, .height = image.desc.size.height };
    }

    pub fn aspect(image: *const Image) vk.ImageAspectFlags {
        return if (image.desc.format == .depth) .{ .depth = true } else .{ .color = true };
    }
};

gpa: std.mem.Allocator,
images: std.ArrayList(Image) = .empty,
/// Per image of the plan, its index in `images`.
current: std.ArrayList(u32) = .empty,

pub fn init(gpa: std.mem.Allocator) Targets {
    return .{ .gpa = gpa };
}

/// Frees every image. The GPU must be done with them.
pub fn deinit(targets: *Targets, context: *const Context, allocator: *GpuAllocator) void {
    for (targets.images.items) |*image| destroyImage(context, allocator, image);
    targets.images.deinit(targets.gpa);
    targets.current.deinit(targets.gpa);
}

/// Finds or makes an image for each of `wanted`, in order, and frees those
/// long unused. Those of depth can be read by shaders, private or not, as
/// particles and fog fade by it. Call after waiting for the fence of the frame about to
/// record, `submitted` frames in.
pub fn ready(
    targets: *Targets,
    context: *const Context,
    allocator: *GpuAllocator,
    textures: *const Textures,
    wanted: []const frame_plan.ImageDesc,
    screen_format: vk.Format,
    submitted: u64,
) (Error || std.mem.Allocator.Error)!void {
    targets.freeUnused(context, allocator, submitted);
    targets.current.clearRetainingCapacity();
    try targets.current.ensureTotalCapacity(targets.gpa, wanted.len);
    for (wanted) |desc| {
        const sampled = !desc.private or desc.format == .depth;
        const index = targets.find(desc, vulkanFormat(desc.format, screen_format), sampled) orelse try targets.create(context, allocator, textures, desc, screen_format, sampled);
        targets.images.items[index].used_at = submitted;
        targets.current.appendAssumeCapacity(index);
    }
}

/// The image for image `planned` of the plan given to `ready`.
pub fn get(targets: *const Targets, planned: u32) *Image {
    return &targets.images.items[targets.current.items[planned]];
}

/// The pixel format targets of `format` have.
pub fn vulkanFormat(format: Frame.Format, screen_format: vk.Format) vk.Format {
    // Every device can draw into, blend, and sample these.
    return switch (format) {
        .hdr => .r16g16b16a16_sfloat,
        .color => .r8g8b8a8_srgb,
        .mask => .r8_unorm,
        .screen => screen_format,
        .depth => depth_format,
    };
}

/// An image like `desc` that this frame's plan does not use yet.
fn find(targets: *const Targets, desc: frame_plan.ImageDesc, format: vk.Format, sampled: bool) ?u32 {
    for (targets.images.items, 0..) |image, i| {
        if (image.format != format or image.sampled != sampled or !std.meta.eql(image.desc, desc)) continue;
        if (std.mem.findScalar(u32, targets.current.items, @intCast(i)) == null) return @intCast(i);
    }
    return null;
}

fn freeUnused(targets: *Targets, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    comptime std.debug.assert(unused_frames_max > FrameSync.frames_in_flight);
    var i: usize = 0;
    while (i < targets.images.items.len) {
        const image = &targets.images.items[i];
        if (image.used_at + unused_frames_max >= submitted) {
            i += 1;
            continue;
        }
        destroyImage(context, allocator, image);
        _ = targets.images.swapRemove(i);
    }
}

fn create(
    targets: *Targets,
    context: *const Context,
    allocator: *GpuAllocator,
    textures: *const Textures,
    desc: frame_plan.ImageDesc,
    screen_format: vk.Format,
    sampled: bool,
) (Error || std.mem.Allocator.Error)!u32 {
    const max = context.gpu.properties.limits.max_image_dimension_2d;
    if (desc.size.width > max or desc.size.height > max) {
        log.err(.render, "a {d}x{d} target is over this device's limit of {d}", .{ desc.size.width, desc.size.height, max });
        return error.TargetCreateFailed;
    }
    try targets.images.ensureUnusedCapacity(targets.gpa, 1);
    const slot = targets.freeSlot() orelse return failed("finding a free descriptor", error.TooManyTargets);
    const vkd = context.device.api();
    const format = vulkanFormat(desc.format, screen_format);
    const attachment: vk.ImageUsageFlags = if (desc.format == .depth) .{ .depth_stencil_attachment = true } else .{ .color_attachment = true };
    const readable: vk.ImageUsageFlags = .{ .sampled = true, .transfer_src = true, .transfer_dst = true };
    const handle = vkd.createImage(&.{
        .image_type = .@"2d",
        .format = format,
        .extent = .{ .width = desc.size.width, .height = desc.size.height, .depth = 1 },
        .mip_levels = 1,
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        // A scene's own depth is still copied from, by glass.
        .usage = attachment.merge(if (desc.private) .{ .transfer_src = true, .sampled = sampled } else readable),
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null) catch |err| return failed("creating the image", err);
    errdefer vkd.destroyImage(handle, null);
    const allocation = try allocator.alloc(vkd.getImageMemoryRequirements(handle), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindImageMemory(handle, allocation.memory, allocation.offset) catch |err| return failed("binding its memory", err);
    const view = vkd.createImageView(&.{
        .image = handle,
        .view_type = .@"2d",
        .format = format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{
            .aspect_mask = if (desc.format == .depth) .{ .depth = true } else .{ .color = true },
            .base_mip_level = 0,
            .level_count = 1,
            .base_array_layer = 0,
            .layer_count = 1,
        },
    }, null) catch |err| return failed("creating its view", err);
    if (sampled) textures.writeTarget(vkd, slot, view);
    log.debug(.render, "{t} target {d}x{d}", .{ desc.format, desc.size.width, desc.size.height });
    targets.images.appendAssumeCapacity(.{
        .desc = desc,
        .format = format,
        .handle = handle,
        .view = view,
        .allocation = allocation,
        .slot = slot,
        .sampled = sampled,
        .used_at = 0,
    });
    return @intCast(targets.images.items.len - 1);
}

fn freeSlot(targets: *const Targets) ?u32 {
    var used: std.StaticBitSet(Textures.targets_max) = .empty;
    for (targets.images.items) |image| used.set(image.slot);
    var free = used.iterator(.{ .kind = .unset });
    return @intCast(free.next() orelse return null);
}

fn destroyImage(context: *const Context, allocator: *GpuAllocator, image: *const Image) void {
    const vkd = context.device.api();
    vkd.destroyImageView(image.view, null);
    vkd.destroyImage(image.handle, null);
    allocator.free(image.allocation);
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "target: {s} failed: {t}", .{ what, err });
    return error.TargetCreateFailed;
}

/// The barrier from `from` to `to` when one is needed: a read after a read
/// in the same layout needs none. `discard` drops what the image held.
pub fn barrierBetween(from: State, to: State, discard: bool) ?struct { src: State, dst: State } {
    if (!from.writes and !to.writes and from.layout == to.layout) return null;
    var src = from;
    // Only writes have to reach memory; reads are only waited for.
    if (!from.writes) src.access = .{};
    if (discard) src.layout = .undefined;
    return .{ .src = src, .dst = to };
}

/// The state after `to` follows `from` with no barrier between them.
pub fn joined(from: State, to: State) State {
    return .{ .stage = from.stage.merge(to.stage), .access = from.access.merge(to.access), .layout = to.layout, .writes = from.writes or to.writes };
}

const testing = std.testing;

test "reads in one layout need no barrier between them, anything else does" {
    try testing.expectEqual(null, barrierBetween(.sampled, .sampled, false));
    try testing.expect(barrierBetween(.sampled, .copy_from, false) != null);
    try testing.expect(barrierBetween(.color, .color, false) != null);
    try testing.expect(barrierBetween(.color, .sampled, false) != null);
    const after_read = barrierBetween(.sampled, .color, true).?;
    try testing.expectEqual(vk.AccessFlags2{}, after_read.src.access);
    try testing.expectEqual(vk.ImageLayout.undefined, after_read.src.layout);
    try testing.expectEqual(State.sampled.stage, after_read.src.stage);
}
