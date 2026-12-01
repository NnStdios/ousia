const zclay = @import("zclay");
const Ui = @import("../Ui.zig");

/// An on/off switch for `value`; a click flips it. True when it changed.
pub fn toggle(ui: *Ui, id: Ui.Id, value: *bool) bool {
    const element = id.element();
    _ = ui.press(element);
    const changed = ui.clicked(element);
    if (changed) value.* = !value.*;

    const theme = &ui.theme;
    const hovered = ui.hovered(element);
    const knob = theme.toggle_height - 2 * theme.toggle_inset;
    zclay.UI()(.{
        .id = element,
        .layout = .{
            .sizing = .{ .w = .fixed(theme.toggle_width), .h = .fixed(theme.toggle_height) },
            .padding = .all(@intFromFloat(theme.toggle_inset)),
            .child_alignment = .{ .x = if (value.*) .right else .left, .y = .center },
        },
        .background_color = if (value.*)
            (if (hovered) theme.accent_hovered else theme.accent)
        else if (hovered) theme.control_hovered else theme.control,
        .corner_radius = .all(theme.toggle_height / 2),
    })({
        zclay.UI()(.{
            .layout = .{ .sizing = .{ .w = .fixed(knob), .h = .fixed(knob) } },
            .background_color = theme.knob,
            .corner_radius = .all(knob / 2),
        })({});
    });
    return changed;
}
