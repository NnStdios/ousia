//! Turns Clay's render commands into draw-list quads, with rectangles,
//! borders, and images rounded by their `corner_radius` and the UI's
//! corner power. Custom elements are `ClippedText`. Selected text gets its
//! highlight behind it. Culls what its clips or
//! the screen hide, since Clay's own culling is off (see `Ui.init`).

const std = @import("std");
const renderer = @import("renderer");
const zclay = @import("zclay");
const ClipStack = @import("ClipStack.zig");
const ClippedText = @import("ClippedText.zig");
const CustomElement = @import("CustomElement.zig").CustomElement;
const GlyphAtlas = @import("font/GlyphAtlas.zig");
const Shaper = @import("font/Shaper.zig");
const TextMeasure = @import("font/TextMeasure.zig");
const laid_out_text = @import("laid_out_text.zig");
const text = @import("font/text.zig");

const DrawList = renderer.DrawList;
const Rect = DrawList.Rect;

/// What to draw as selected.
pub const Highlights = struct {
    parts: []const laid_out_text.Highlight = &.{},
    color: DrawList.Color = .{ 0, 0, 0, 0 },
};

/// Adds `commands`, already in drawing order, to `list`, every corner
/// curved by `corner_power` (`DrawList.CornerRadius.power`), leaving out
/// what lies outside its clip or `area` (the layout's own rectangle). An
/// image element's `image_data` must point to a `renderer.Texture`.
/// `highlights` is drawn behind the text it is part of.
pub fn draw(commands: []const zclay.RenderCommand, area: Rect, list: *DrawList, gfx: *renderer.Renderer, atlas: *GlyphAtlas, shaper: *Shaper, corner_power: f32, highlights: Highlights) GlyphAtlas.Error!void {
    var clips: ClipStack = .{};
    for (commands) |*command| {
        const box = rect(command.bounding_box);
        const is_clip = command.command_type == .scissor_start or command.command_type == .scissor_end;
        if (!is_clip and !clips.shows(area, box)) continue;
        switch (command.command_type) {
            .rectangle => {
                const data = command.render_data.rectangle;
                try list.roundedQuad(box, data.background_color, cornerRadius(data.corner_radius, corner_power));
            },
            .border => try drawBorder(list, box, command.render_data.border, corner_power),
            .text => {
                try drawHighlights(list, shaper, command, highlights);
                try drawText(list, gfx, atlas, shaper, box, command.render_data.text);
            },
            .image => try drawImage(list, box, command.render_data.image, corner_power),
            .scissor_start => list.setClip(clips.push(box)),
            .scissor_end => list.setClip(clips.pop()),
            .custom => try drawCustom(list, gfx, atlas, shaper, &clips, box, command, highlights),
            .none => {},
        }
    }
}

fn rect(box: zclay.BoundingBox) Rect {
    return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
}

fn cornerRadius(radius: zclay.CornerRadius, power: f32) DrawList.CornerRadius {
    return .{
        .power = power,
        .top_left = radius.top_left,
        .top_right = radius.top_right,
        .bottom_right = radius.bottom_right,
        .bottom_left = radius.bottom_left,
    };
}

/// Clay borders sit inside the element's box. `between_children` is not drawn.
fn drawBorder(list: *DrawList, box: Rect, border: zclay.BorderRenderData, corner_power: f32) std.mem.Allocator.Error!void {
    try list.border(box, border.color, cornerRadius(border.corner_radius, corner_power), .{
        .left = @floatFromInt(border.width.left),
        .right = @floatFromInt(border.width.right),
        .top = @floatFromInt(border.width.top),
        .bottom = @floatFromInt(border.width.bottom),
    });
}

fn drawText(list: *DrawList, gfx: *renderer.Renderer, atlas: *GlyphAtlas, shaper: *Shaper, box: Rect, data: zclay.TextRenderData) GlyphAtlas.Error!void {
    const utf8 = data.string_contents.chars[0..@intCast(data.string_contents.length)];
    const style: text.Style = .{
        .face = @fromBackingInt(data.font_id),
        .size = std.math.clamp(data.font_size, 1, text.max_size),
        .color = data.text_color,
    };
    try text.draw(list, gfx, atlas, shaper, style, utf8, .{ box.x, box.y });
}

fn drawCustom(list: *DrawList, gfx: *renderer.Renderer, atlas: *GlyphAtlas, shaper: *Shaper, clips: *ClipStack, box: Rect, command: *const zclay.RenderCommand, highlights: Highlights) GlyphAtlas.Error!void {
    const element: *const CustomElement = @ptrCast(@alignCast(command.render_data.custom.custom_data orelse return));
    switch (element.*) {
        .clipped_text => |*clipped| try drawClippedText(list, gfx, atlas, shaper, clips, box, clipped, command, highlights),
        .backdrop => |effect| try list.backdrop(effect),
    }
}

/// Draws a `ClippedText` cut to `box` within the current clip, then puts
/// the current clip back. Text that fits its box is drawn without a clip
/// of its own, since each clip change splits the draw list's batches.
fn drawClippedText(list: *DrawList, gfx: *renderer.Renderer, atlas: *GlyphAtlas, shaper: *Shaper, clips: *ClipStack, box: Rect, clipped: *const ClippedText, command: *const zclay.RenderCommand, highlights: Highlights) GlyphAtlas.Error!void {
    const style: text.Style = .{ .face = clipped.face, .size = std.math.clamp(clipped.size, 1, text.max_size), .color = clipped.color };
    const origin: [2]f32 = .{ box.x - clipped.offset, box.y };
    const measured = (TextMeasure{ .shaper = shaper }).measure(style.face, style.size, clipped.text);
    if (clipped.offset == 0 and measured.width <= box.width and measured.height <= box.height) {
        try drawHighlights(list, shaper, command, highlights);
        return text.draw(list, gfx, atlas, shaper, style, clipped.text, origin);
    }
    list.setClip(clips.push(box));
    defer list.setClip(clips.pop());
    try drawHighlights(list, shaper, command, highlights);
    try text.draw(list, gfx, atlas, shaper, style, clipped.text, origin);
}

/// Fills behind the parts of `command`'s text that are selected, within the current clip.
fn drawHighlights(list: *DrawList, shaper: *Shaper, command: *const zclay.RenderCommand, highlights: Highlights) std.mem.Allocator.Error!void {
    if (highlights.parts.len == 0) return;
    const row = laid_out_text.row(command) orelse return;
    const measure: TextMeasure = .{ .shaper = shaper };
    for (highlights.parts) |part| {
        if (part.id) |id| if (id != row.id) continue;
        const selected = laid_out_text.overlap(row.text, part.text) orelse continue;
        const left = measure.measure(row.face, row.size, row.text[0..selected.start]).width;
        const right = measure.measure(row.face, row.size, row.text[0..selected.end]);
        try list.quad(.{
            .x = row.box.x - row.scroll + left,
            .y = row.box.y,
            .width = right.width - left,
            .height = right.height,
        }, highlights.color);
    }
}

fn drawImage(list: *DrawList, box: Rect, image: zclay.ImageRenderData, corner_power: f32) std.mem.Allocator.Error!void {
    const texture: *const renderer.Texture = @ptrCast(@alignCast(image.image_data orelse return));
    // Clay leaves the tint all zero when the element sets no colour.
    const untinted = std.mem.allEqual(f32, &image.background_color, 0);
    const tint: DrawList.Color = if (untinted) .{ 1, 1, 1, 1 } else image.background_color;
    try list.roundedTexturedQuad(box, texture.*, .full_uv, tint, cornerRadius(image.corner_radius, corner_power));
}

test "a border becomes one outline quad with its widths and corners" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    const border: zclay.BorderRenderData = .{
        .color = .{ 1, 1, 1, 1 },
        .corner_radius = .{ .top_left = 1, .top_right = 2, .bottom_left = 3, .bottom_right = 4 },
        .width = .{ .left = 1, .right = 2, .top = 3, .bottom = 4 },
    };
    const box: Rect = .{ .x = 10, .y = 20, .width = 100, .height = 50 };
    try drawBorder(&list, box, border, 4);
    try std.testing.expectEqual(1, list.quads.items.len);
    const quad = list.quads.items[0];
    try std.testing.expectEqual(box, quad.rect);
    try std.testing.expectEqual(DrawList.BorderWidth{ .left = 1, .right = 2, .top = 3, .bottom = 4 }, quad.border.?);
    try std.testing.expectEqual(DrawList.CornerRadius{ .top_left = 1, .top_right = 2, .bottom_right = 4, .bottom_left = 3, .power = 4 }, quad.corner_radius);
}
