const zclay = @import("zclay");
const Ui = @import("../Ui.zig");

/// Shows `text` under the widget `target` once the pointer has rested on
/// it for `Theme.tooltip_delay_seconds`. Call each frame after declaring
/// `target`; `text` must stay valid until `end`. When targets overlap, the
/// first declared wins.
pub fn tooltip(ui: *Ui, target: Ui.Id, text: []const u8) void {
    const element = target.element();
    if (ui.input.pointer_down or !ui.pointerOver(element)) return;
    if (ui.hover_seen and ui.hover_target != element.id) return;
    if (ui.hover_target != element.id) {
        ui.hover_target = element.id;
        ui.hover_seconds = 0;
    }
    ui.hover_seen = true;
    const theme = &ui.theme;
    if (ui.hover_seconds < theme.tooltip_delay_seconds) return;
    zclay.UI()(.{
        .floating = .{
            .attach_to = .to_element_with_id,
            .parentId = element.id,
            .attach_points = .{ .element = .left_top, .parent = .left_bottom },
            .offset = .{ .x = 0, .y = @floatFromInt(theme.gap) },
            .z_index = 200,
            // So the tooltip never takes the hover from its own target.
            .pointer_capture_mode = .passthrough,
        },
        .layout = .{
            .sizing = .{ .w = .fitMinMax(.{ .max = theme.tooltip_width_max }) },
            .padding = .axes(theme.gap, theme.control_padding),
        },
        .background_color = theme.tooltip,
        .corner_radius = .all(theme.control_radius),
        .border = .{ .color = theme.panel_border, .width = .outside(theme.border_width) },
    })({
        zclay.text(text, .{ .font_id = Ui.fontId(ui.face), .font_size = theme.small_font_size, .color = theme.text });
    });
}
