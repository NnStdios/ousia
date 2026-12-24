//! Containers and text for building screens without Clay's types: a box
//! is declared as `box(.{...})({ children })`, as zclay's `UI()` is.

const zclay = @import("zclay");
const renderer = @import("renderer");
const Ui = @import("../Ui.zig");
const Theme = @import("../Theme.zig");
const FontSet = @import("../font/FontSet.zig");
const CustomElement = @import("../CustomElement.zig").CustomElement;

const Color = renderer.DrawList.Color;

/// How a box is sized along one axis.
pub const Size = union(enum) {
    /// Just big enough for its children.
    fit,
    /// Takes the room its parent has left, shared with other growing siblings.
    grow,
    /// Exactly this many pixels.
    fixed: f32,

    fn axis(size: Size) zclay.SizingAxis {
        return switch (size) {
            .fit => .fit,
            .grow => .grow,
            .fixed => |pixels| .fixed(pixels),
        };
    }
};

pub const Box = struct {
    /// Names the box, for a tooltip or a scroll area to find it.
    id: ?Ui.Id = null,
    /// Lays children out in a `row` (left to right) or a `column` (top to bottom).
    direction: enum { row, column } = .column,
    width: Size = .fit,
    height: Size = .fit,
    /// Pixels between the edge and the children.
    padding: u16 = 0,
    /// Pixels between neighbouring children.
    gap: u16 = 0,
    align_x: zclay.LayoutAlignmentX = .left,
    align_y: zclay.LayoutAlignmentY = .top,
    background: Color = .{ 0, 0, 0, 0 },
    corner_radius: f32 = 0,
    border_color: Color = .{ 0, 0, 0, 0 },
    border_width: u16 = 0,
    /// Applied behind the box's children, over the whole window. Must stay valid until `Ui.end`.
    backdrop: ?*const CustomElement = null,
    /// Lifts the box out of its parent's layout and pins it to the screen;
    /// null lays it out in its parent.
    floating: ?Floating = null,
};

/// Where a floating box sits. The pointer passes through it to what is below.
pub const Floating = struct {
    /// The screen point the box is pinned to, by the same point of its own: `.right_top` sits in the top right corner.
    anchor: zclay.FloatingAttachPointType,
    /// Pixels from `anchor`, +X right, +Y down.
    offset: [2]f32 = .{ 0, 0 },
    /// Higher draws on top; the console is 100.
    z_index: i16 = 0,
};

/// Opens a box; the returned function, called with a block of children,
/// closes it: `box(.{ .gap = 8 })({ ... })`.
pub inline fn box(options: Box) fn (void) void {
    return zclay.UI()(declaration(options));
}

/// `box`'s Clay declaration, for widgets that add to it.
pub fn declaration(options: Box) zclay.ElementDeclaration {
    var result: zclay.ElementDeclaration = .{
        .layout = .{
            .direction = switch (options.direction) {
                .row => .left_to_right,
                .column => .top_to_bottom,
            },
            .sizing = .{ .w = options.width.axis(), .h = options.height.axis() },
            .padding = .all(options.padding),
            .child_gap = options.gap,
            .child_alignment = .{ .x = options.align_x, .y = options.align_y },
        },
        .background_color = options.background,
        .corner_radius = .all(options.corner_radius),
        .border = .{ .color = options.border_color, .width = .outside(options.border_width) },
    };
    if (options.id) |id| result.id = id.element();
    if (options.backdrop) |backdrop| result.custom = .{ .custom_data = @constCast(backdrop) };
    if (options.floating) |floating| result.floating = .{
        .attach_to = .to_root,
        .attach_points = .{ .element = floating.anchor, .parent = floating.anchor },
        .offset = .{ .x = floating.offset[0], .y = floating.offset[1] },
        .z_index = floating.z_index,
        .pointer_capture_mode = .passthrough,
    };
    return result;
}

/// A box with the theme's panel background, outline, and padding.
pub fn panel(theme: *const Theme, options: Box) Box {
    var styled = options;
    styled.background = theme.panel;
    styled.corner_radius = theme.panel_radius;
    styled.border_color = theme.panel_border;
    styled.border_width = theme.border_width;
    styled.padding = theme.panel_padding;
    styled.gap = theme.gap;
    return styled;
}

/// A box filling its parent with its children centred, such as a screen's root.
pub const centered: Box = .{ .width = .grow, .height = .grow, .align_x = .center, .align_y = .center };

pub const TextStyle = enum { body, title, dim };

/// A line of text in the theme's font; `utf8` must stay valid until `end`.
pub fn label(ui: *const Ui, utf8: []const u8, style: TextStyle) void {
    const theme = &ui.theme;
    zclay.text(utf8, .{
        .font_id = Ui.fontId(ui.face),
        .font_size = switch (style) {
            .body => theme.font_size,
            .title => theme.title_font_size,
            .dim => theme.small_font_size,
        },
        .color = if (style == .dim) theme.text_dim else theme.text,
        .wrap_mode = .none,
    });
}

/// Text in the theme's body size that goes on in a new line where its parent's
/// room ends, and at every `\n`; `utf8` must stay valid until `end`.
pub fn paragraph(ui: *const Ui, utf8: []const u8) void {
    zclay.text(utf8, .{ .font_id = Ui.fontId(ui.face), .font_size = ui.theme.font_size, .color = ui.theme.text, .wrap_mode = .words });
}

/// Text in the theme's body size and `color`, without wrapping.
pub fn coloredText(ui: *const Ui, utf8: []const u8, size: u16, color: Color) void {
    zclay.text(utf8, .{ .font_id = Ui.fontId(ui.face), .font_size = size, .color = color, .wrap_mode = .none });
}

/// Text clipped to the room its parent gives it (the rest of the row).
/// While `sliding`, and nothing is selected in it, text too wide for that room slides to show its end and
/// back, pausing at each end. `element` names the text's box and must be
/// unique on screen; `utf8` must stay valid until `end`.
pub fn scrollingText(ui: *Ui, element: zclay.ElementId, utf8: []const u8, size: u16, color: Color, sliding: bool) void {
    const room = zclay.getElementData(element);
    var offset: f32 = 0;
    if (ui.selected.heldScroll(ui, element.id)) |held| {
        offset = held;
    } else if (sliding and room.found) {
        const overflow = ui.measure.measure(ui.face, size, utf8).width - room.bounding_box.width;
        if (overflow > 0) {
            if (ui.textScrollSeconds(element)) |seconds| {
                offset = slideOffset(overflow, seconds, ui.theme.text_scroll_speed, ui.theme.text_scroll_pause_seconds);
            }
        }
    }
    clippedText(ui, element, utf8, .{ .face = ui.face, .size = size, .color = color }, offset);
}

/// How `clippedText` draws.
pub const TextLook = struct {
    face: FontSet.FaceId,
    size: u16,
    color: Color,
};

/// Text in a box taking the rest of its row, cut at the box's edges and
/// slid `offset` pixels left. `element` names the box; `utf8` must stay
/// valid until `end`.
pub fn clippedText(ui: *Ui, element: zclay.ElementId, utf8: []const u8, look: TextLook, offset: f32) void {
    const height = ui.measure.height(look.face, look.size, utf8);
    const data = ui.clippedText(.{ .text = utf8, .face = look.face, .size = look.size, .color = look.color, .offset = offset });
    zclay.UI()(.{
        .id = element,
        .layout = .{ .sizing = .{ .w = .grow, .h = .fixed(height) } },
        .custom = .{ .custom_data = if (data) |text| @constCast(text) else null },
    })({
        // Out of frame room: show the text unclipped rather than not at all.
        if (data == null) coloredText(ui, utf8, look.size, look.color);
    });
}

/// How far text `overflow` pixels too wide has slid after `seconds`: it
/// rests at the start for `pause` seconds, slides to the end at `speed`
/// pixels per second, rests there, slides back, and repeats.
pub fn slideOffset(overflow: f32, seconds: f32, speed: f32, pause: f32) f32 {
    if (overflow <= 0 or speed <= 0) return 0;
    const travel = overflow / speed;
    var t = @mod(seconds, 2 * (pause + travel));
    if (t < pause) return 0;
    t -= pause;
    if (t < travel) return t * speed;
    t -= travel;
    if (t < pause) return overflow;
    return overflow - (t - pause) * speed;
}

/// Empty room that grows to push its siblings apart.
pub fn spacer() void {
    zclay.UI()(.{ .layout = .{ .sizing = .grow } })({});
}

test "overflowing text rests, slides to its end, rests, and slides back" {
    const expectEqual = @import("std").testing.expectEqual;
    try expectEqual(0, slideOffset(100, 0.5, 50, 1));
    try expectEqual(50, slideOffset(100, 2, 50, 1));
    try expectEqual(100, slideOffset(100, 3.5, 50, 1));
    try expectEqual(50, slideOffset(100, 5, 50, 1));
    try expectEqual(0, slideOffset(100, 6.5, 50, 1));
    try expectEqual(50, slideOffset(100, 8, 50, 1));
    try expectEqual(0, slideOffset(0, 3, 50, 1));
    try expectEqual(0, slideOffset(-20, 3, 50, 1));
}
