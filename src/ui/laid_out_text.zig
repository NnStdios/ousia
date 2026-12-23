//! Finds the text in a finished layout, so the pointer can select it.

const zclay = @import("zclay");
const renderer = @import("renderer");
const ClipStack = @import("ClipStack.zig");
const CustomElement = @import("CustomElement.zig").CustomElement;
const FontSet = @import("font/FontSet.zig");
const text_units = @import("text_units.zig");

/// One row of text as laid out; wrapped text is several.
pub const Row = struct {
    /// The render command's; the same each frame the row is laid out again.
    id: u32,
    /// Within the string the element was given.
    text: []const u8,
    face: FontSet.FaceId,
    size: u16,
    box: zclay.BoundingBox,
    /// Pixels of the text hidden left of `box`.
    scroll: f32 = 0,
};

/// A part of a text to draw as selected.
pub const Highlight = struct {
    /// Only in the row or `ClippedText` with this id; null in any that shows `text`.
    id: ?u32,
    /// Matched by address, so it must be a part of the string the element was given.
    text: []const u8,
};

/// The row `command` draws, or null when it draws no text.
pub fn row(command: *const zclay.RenderCommand) ?Row {
    switch (command.command_type) {
        .text => {
            const data = command.render_data.text;
            return .{
                .id = command.id,
                .text = data.string_contents.chars[0..@intCast(data.string_contents.length)],
                .face = @fromBackingInt(data.font_id),
                .size = data.font_size,
                .box = command.bounding_box,
            };
        },
        .custom => {
            const element: *const CustomElement = @ptrCast(@alignCast(command.render_data.custom.custom_data orelse return null));
            return switch (element.*) {
                .clipped_text => |text| .{
                    .id = command.id,
                    .text = text.text,
                    .face = text.face,
                    .size = text.size,
                    .box = command.bounding_box,
                    .scroll = text.offset,
                },
                .backdrop => null,
            };
        },
        else => return null,
    }
}

/// The row at `point`, unless something is drawn over it.
pub fn rowAt(commands: []const zclay.RenderCommand, point: [2]f32) ?Row {
    var clips: ClipStack = .{};
    var found: ?Row = null;
    for (commands) |*command| {
        const box = command.bounding_box;
        const rect: renderer.DrawList.Rect = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
        switch (command.command_type) {
            .scissor_start => _ = clips.push(rect),
            .scissor_end => _ = clips.pop(),
            // A border's box is mostly empty.
            .border, .none => {},
            else => if (overlaps(clips.current() orelse rect, point) and overlaps(rect, point)) {
                found = row(command);
            },
        }
    }
    return found;
}

fn overlaps(rect: renderer.DrawList.Rect, point: [2]f32) bool {
    return point[0] >= rect.x and point[0] < rect.x + rect.width and point[1] >= rect.y and point[1] < rect.y + rect.height;
}

/// The part of `text` that `selected` covers, by address; null when none.
pub fn overlap(text: []const u8, selected: []const u8) ?text_units.Range {
    const text_start = @intFromPtr(text.ptr);
    const selected_start = @intFromPtr(selected.ptr);
    const start = @max(text_start, selected_start);
    const end = @min(text_start + text.len, selected_start + selected.len);
    if (start >= end) return null;
    return .{ .start = start - text_start, .end = end - text_start };
}

test "a highlight covers only its own part of a row of the same string" {
    const expectEqual = @import("std").testing.expectEqual;
    const line = "one two three";
    const wrapped = line[4..7];
    try expectEqual(1, overlap(wrapped, line[5..13]).?.start);
    try expectEqual(3, overlap(wrapped, line[5..13]).?.end);
    try expectEqual(2, overlap(wrapped, line[0..6]).?.end);
    try expectEqual(null, overlap(wrapped, line[0..4]));
    try expectEqual(null, overlap(wrapped, line[7..13]));
    try expectEqual(null, overlap(wrapped, line[5..5]));
}
