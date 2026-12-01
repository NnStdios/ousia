const Ui = @import("../Ui.zig");
const field = @import("field.zig");

/// A field for typing over `value`, `width` pixels wide (null for the
/// theme's): press it to edit, Enter or Tab or a press elsewhere keeps the
/// text, Escape drops it. Returns the kept text on the frame it is kept,
/// valid until the next `begin`, or null.
pub fn textField(ui: *Ui, id: Ui.Id, value: []const u8, width: ?f32) ?[]const u8 {
    const element = id.element();
    var kept: ?[]const u8 = null;
    switch (field.input(ui, element, value)) {
        .none => {},
        .cancel => ui.focus = null,
        .commit => {
            kept = ui.print("{s}", .{ui.edit.text()});
            ui.focus = null;
        },
    }
    field.draw(ui, element, kept orelse value, width orelse ui.theme.field_width, false);
    return kept;
}
