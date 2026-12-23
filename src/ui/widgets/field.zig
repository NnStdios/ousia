//! What number and text fields share: focusing on a press, editing the
//! focused text with typed text, keys, and the pointer, and drawing the box.

const zclay = @import("zclay");
const Ui = @import("../Ui.zig");
const edit_line = @import("edit_line.zig");
const layout = @import("layout.zig");

pub const Event = enum {
    none,
    /// Enter or Tab, or a press somewhere else: keep the edited text.
    commit,
    /// Escape: drop the edited text.
    cancel,
};

/// Handles this frame's input for the field `element`, which shows `shown`
/// while it has no focus; the edited text is `ui.edit` while it does.
pub fn input(ui: *Ui, element: zclay.ElementId, shown: []const u8) Event {
    const view = edit_line.view(textElement(element), look(ui, false));
    if (ui.press(element)) {
        ui.requestFocus(element, shown);
        const edit = if (ui.hasFocus(element)) &ui.edit else &ui.focus_request_text;
        if (view) |v| edit_line.press(ui, edit, v);
        return .none;
    }
    if (!ui.hasFocus(element)) return .none;
    if (ui.pressed) return .commit;
    if (ui.isActive(element)) if (view) |v| edit_line.drag(ui, &ui.edit, v);
    ui.edit.insert(ui.input.text);
    for (ui.input.keys) |key| switch (key) {
        .enter, .tab => return .commit,
        .escape => return .cancel,
        else => _ = ui.edit.handleKey(key, ui.clipboard),
    };
    return .none;
}

/// Draws the field `width` pixels wide: `ui.edit` with a caret while it has
/// focus, `shown` otherwise. `invalid` text is drawn in the theme's invalid colour.
pub fn draw(ui: *Ui, element: zclay.ElementId, shown: []const u8, width: f32, invalid: bool) void {
    const theme = &ui.theme;
    const focused = ui.hasFocus(element);
    zclay.UI()(.{
        .id = element,
        .layout = .{
            .sizing = .{ .w = .fixed(width), .h = .fixed(theme.control_height) },
            .padding = .axes(0, theme.control_padding),
            .child_alignment = .{ .y = .center },
        },
        .background_color = if (ui.hovered(element) and !focused) theme.control_hovered else theme.control,
        .corner_radius = .all(theme.control_radius),
        .border = .{ .color = if (focused) theme.focus else .{ 0, 0, 0, 0 }, .width = .outside(theme.border_width) },
    })({
        if (focused) {
            edit_line.draw(ui, textElement(element), &ui.edit, .{
                .text = look(ui, invalid),
                .caret = theme.caret,
                .caret_width = theme.caret_width,
                .z_index = 1,
            });
        } else {
            layout.clippedText(ui, textElement(element), shown, look(ui, invalid), 0);
        }
    });
}

fn textElement(element: zclay.ElementId) zclay.ElementId {
    return Ui.childId(element, "text", 0);
}

fn look(ui: *const Ui, invalid: bool) layout.TextLook {
    const theme = &ui.theme;
    return .{ .face = ui.face, .size = theme.font_size, .color = if (invalid) theme.text_invalid else theme.text };
}
