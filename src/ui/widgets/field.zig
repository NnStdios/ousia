//! What number and text fields share: focusing on a press, editing the
//! focused text with typed text and keys, and drawing the box with a caret.

const zclay = @import("zclay");
const Ui = @import("../Ui.zig");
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
    if (ui.press(element)) {
        ui.requestFocus(element, shown);
        return .none;
    }
    if (!ui.hasFocus(element)) return .none;
    if (ui.pressed) return .commit;
    ui.edit.insert(ui.input.text);
    for (ui.input.keys) |key| switch (key) {
        .enter, .tab => return .commit,
        .escape => return .cancel,
        .backspace => ui.edit.backspace(),
        .delete => ui.edit.delete(),
        .left => ui.edit.left(),
        .right => ui.edit.right(),
        .home => ui.edit.home(),
        .end => ui.edit.end(),
    };
    return .none;
}

/// Draws the field `width` pixels wide: `ui.edit` with a caret while it has
/// focus, `shown` otherwise. `invalid` text is drawn in the theme's invalid colour.
pub fn draw(ui: *Ui, element: zclay.ElementId, shown: []const u8, width: f32, invalid: bool) void {
    const theme = &ui.theme;
    const focused = ui.hasFocus(element);
    const text = if (focused) ui.edit.text() else shown;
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
        layout.clippedText(ui, Ui.childId(element, "text", 0), text, theme.font_size, if (invalid) theme.text_invalid else theme.text, 0);
        if (focused) drawCaret(ui);
    });
}

fn drawCaret(ui: *Ui) void {
    const theme = &ui.theme;
    const measured = ui.measure.measure(ui.face, theme.font_size, ui.edit.beforeCaret());
    zclay.UI()(.{
        .floating = .{
            .attach_to = .to_parent,
            .attach_points = .{ .element = .left_center, .parent = .left_center },
            .offset = .{ .x = @as(f32, @floatFromInt(theme.control_padding)) + measured.width, .y = 0 },
            .z_index = 1,
            .clip_to = .to_attached_parent,
        },
        .layout = .{ .sizing = .{ .w = .fixed(theme.caret_width), .h = .fixed(measured.height) } },
        .background_color = theme.caret,
    })({});
}
