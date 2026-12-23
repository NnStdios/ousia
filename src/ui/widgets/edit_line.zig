//! What everything showing a `LineEdit` shares: placing the caret and
//! selecting with the pointer, and drawing the line scrolled so the caret
//! stays in its box. The caller decides which presses and keys it gets.

const std = @import("std");
const zclay = @import("zclay");
const Ui = @import("../Ui.zig");
const LineEdit = @import("../LineEdit.zig");
const FontSet = @import("../font/FontSet.zig");
const layout = @import("layout.zig");

/// The part of the screen a line shows in, which hides what is outside it.
pub const View = struct {
    left: f32,
    width: f32,
    face: FontSet.FaceId,
    size: u16,
};

/// How `draw` shows the line and its caret.
pub const Style = struct {
    text: layout.TextLook,
    caret: @FieldType(layout.TextLook, "color"),
    caret_width: f32,
    /// Of the caret, which floats; must not be under the box it is in.
    z_index: i16,
};

/// Where the last frame drew the line in `element`; null before the first.
pub fn view(element: zclay.ElementId, look: layout.TextLook) ?View {
    const data = zclay.getElementData(element);
    if (!data.found) return null;
    return .{ .left = data.bounding_box.x, .width = data.bounding_box.width, .face = look.face, .size = look.size };
}

/// Puts the caret under the pointer, or selects the word there on a double
/// click. Call on the press that lands on the line.
pub fn press(ui: *const Ui, edit: *LineEdit, shown: View) void {
    const pointer = ui.input.pointer orelse return;
    edit.press(offsetUnder(ui, edit, shown, pointer[0] - shown.left), ui.pressUnit());
}

/// Selects up to the pointer, scrolling while it is past an edge. Call each
/// later frame the line holds the pointer.
pub fn drag(ui: *const Ui, edit: *LineEdit, shown: View) void {
    const pointer = ui.input.pointer orelse return;
    const x = pointer[0] - shown.left;
    const inside = std.math.clamp(x, 0, shown.width);
    const hidden = ui.measure.measure(shown.face, shown.size, edit.text()).width - shown.width;
    // The caret may add to what is hidden, so the end is only a limit going right.
    const limit = @max(hidden, edit.scroll, 0);
    edit.scroll = std.math.clamp(edit.scroll + (x - inside) * ui.theme.drag_scroll_rate * ui.input.dt, 0, limit);
    edit.drag(offsetUnder(ui, edit, shown, inside));
}

fn offsetUnder(ui: *const Ui, edit: *const LineEdit, shown: View, x: f32) usize {
    return ui.measure.offsetAt(shown.face, shown.size, edit.text(), x + edit.scroll);
}

/// Declares the line with its caret and selection in a box named `element`
/// that takes the rest of its row. `edit` must stay valid until `end`.
pub fn draw(ui: *Ui, element: zclay.ElementId, edit: *LineEdit, style: Style) void {
    const caret = ui.measure.measure(style.text.face, style.text.size, edit.beforeCaret());
    const width = ui.measure.measure(style.text.face, style.text.size, edit.text()).width;
    if (view(element, style.text)) |shown| edit.scrollToCaret(caret.width, width, shown.width - style.caret_width);
    // Whole pixels, so the glyphs keep their spacing as the line scrolls.
    const scroll = @round(edit.scroll);
    zclay.UI()(.{ .layout = .{ .sizing = .{ .w = .grow, .h = .fit } } })({
        layout.clippedText(ui, element, edit.text(), style.text, scroll);
        zclay.UI()(.{
            .floating = .{
                .attach_to = .to_parent,
                .attach_points = .{ .element = .left_center, .parent = .left_center },
                .offset = .{ .x = caret.width - scroll, .y = 0 },
                .z_index = style.z_index,
                .clip_to = .to_attached_parent,
                // So a press on the caret, as in a double click, still reaches the line.
                .pointer_capture_mode = .passthrough,
            },
            .layout = .{ .sizing = .{ .w = .fixed(style.caret_width), .h = .fixed(caret.height) } },
            .background_color = style.caret,
        })({});
    });
    ui.highlight(element.id, edit.selectedText());
}
