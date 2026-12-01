const zclay = @import("zclay");
const Ui = @import("../Ui.zig");
const layout = @import("layout.zig");

/// A button with `text`; true on the frame it is clicked (pressed and
/// released over it). `text` must stay valid until `end`.
pub fn button(ui: *Ui, id: Ui.Id, text: []const u8) bool {
    const element = id.element();
    _ = ui.press(element);
    const theme = &ui.theme;
    const pressed_now = ui.isActive(element) and ui.pointerOver(element);
    zclay.UI()(.{
        .id = element,
        .layout = .{
            .sizing = .{ .w = .fitMinMax(.{ .min = theme.button_width_min }), .h = .fixed(theme.control_height) },
            .padding = .axes(0, theme.control_padding),
            .child_alignment = .center,
        },
        .background_color = if (pressed_now) theme.control_pressed else if (ui.hovered(element)) theme.control_hovered else theme.control,
        .corner_radius = .all(theme.control_radius),
    })({
        layout.coloredText(ui, text, theme.font_size, theme.text);
    });
    return ui.clicked(element);
}
