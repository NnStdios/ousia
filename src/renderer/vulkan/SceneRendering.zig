//! The drawing of a scene into its targets, which a pass in the middle of
//! it may pause, to draw into other images or read these, and go on with.

const vk = @import("vulkan");
const barrier = @import("barrier.zig");
const Targets = @import("Targets.zig");

const State = Targets.State;

/// Borrows the targets, for one recording. Going on loads both images, so
/// the drawing being paused must store them.
pub const SceneRendering = @This();

/// One of the images the scene is drawn into.
pub const Attachment = struct {
    image: vk.Image,
    view: vk.ImageView,
    format: vk.Format,
    state: *State,
    /// Among the bindless textures; null when shaders cannot read it.
    descriptor: ?u32 = null,
};

color: Attachment,
depth: Attachment,
extent: vk.Extent2D,
/// Whether it goes on without writing any depth, which shaders may then read.
shares_depth: bool = false,

/// Pauses the scene's drawing.
pub fn pause(_: SceneRendering, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    vkd.cmdEndRendering(command_buffer);
}

/// Goes on with the scene's drawing where `pause` left it.
pub fn proceed(rendering: SceneRendering, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    rendering.proceedWith(vkd, command_buffer, &.{}, .{ .offset = .{ .x = 0, .y = 0 }, .extent = rendering.extent });
}

/// Goes on only within `area`, also drawing into `more`, which come after
/// the scene's colour. Ends as `pause` does.
pub fn proceedWith(rendering: SceneRendering, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, more: []const vk.RenderingAttachmentInfo, area: vk.Rect2D) void {
    use(vkd, command_buffer, rendering.color.image, rendering.color.state, .{ .color = true }, State.color, 1);
    use(vkd, command_buffer, rendering.depth.image, rendering.depth.state, .{ .depth = true }, if (rendering.shares_depth) State.depth_shared else State.depth, 1);
    var colors: [colors_max]vk.RenderingAttachmentInfo = undefined;
    colors[0] = attachment(rendering.color.view, .color_attachment_optimal);
    @memcpy(colors[1..][0..more.len], more);
    var depth = attachment(rendering.depth.view, if (rendering.shares_depth) State.depth_shared.layout else State.depth.layout);
    // Storing counts as writing, which nothing later waits for.
    if (rendering.shares_depth) depth.store_op = .none;
    begin(vkd, command_buffer, area, colors[0 .. 1 + more.len], &depth);
}

/// The most colour images every GPU can draw into at once.
pub const colors_max = 4;

/// Begins drawing into images of any kind; `cmdEndRendering` ends it.
pub fn begin(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, area: vk.Rect2D, colors: []const vk.RenderingAttachmentInfo, depth: ?*const vk.RenderingAttachmentInfo) void {
    vkd.cmdBeginRendering(command_buffer, &.{
        .render_area = area,
        .layer_count = 1,
        .view_mask = 0,
        .color_attachment_count = @intCast(colors.len),
        .p_color_attachments = colors.ptr,
        .p_depth_attachment = depth,
    });
}

/// An image drawn over what it holds, and kept.
pub fn attachment(view: vk.ImageView, layout: vk.ImageLayout) vk.RenderingAttachmentInfo {
    return .{
        .image_view = view,
        .image_layout = layout,
        .resolve_mode = .{},
        .resolve_image_layout = .undefined,
        .load_op = .load,
        .store_op = .store,
        .clear_value = .{ .color = .{ .float_32 = .{ 0, 0, 0, 0 } } },
    };
}

/// Makes `image`'s first `levels` levels, in `state`, ready for `to`, keeping
/// what they hold. Outside any drawing.
pub fn use(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, image: vk.Image, state: *State, aspect: vk.ImageAspectFlags, to: State, levels: u32) void {
    const between = Targets.barrierBetween(state.*, to, false) orelse {
        state.* = Targets.joined(state.*, to);
        return;
    };
    barrier.transition(vkd, command_buffer, image, .{
        .src_stage_mask = between.src.stage,
        .src_access_mask = between.src.access,
        .dst_stage_mask = between.dst.stage,
        .dst_access_mask = between.dst.access,
        .old_layout = between.src.layout,
        .new_layout = between.dst.layout,
        .level_count = levels,
        .aspect = aspect,
    });
    state.* = to;
}
