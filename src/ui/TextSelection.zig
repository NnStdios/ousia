//! Selecting and copying text that is not a field: any row of text a press
//! lands on, unless a widget takes the press, so buttons and sliders work
//! as if it were not there. One row at a time holds a selection.

const std = @import("std");
const zclay = @import("zclay");
const Ui = @import("Ui.zig");
const LineEdit = @import("LineEdit.zig");
const edit_line = @import("widgets/edit_line.zig");
const laid_out_text = @import("laid_out_text.zig");
const text_units = @import("text_units.zig");

/// Plain data; starts with nothing selected.
pub const TextSelection = @This();

/// The row's `laid_out_text.Row.id`.
id: ?u32 = null,
/// A copy of the row's text, never edited, with what is selected of it.
line: LineEdit = .{},

/// Acts on this frame's press, drag, and keys over the layout just
/// finished, and highlights the result. A row that changes or goes away
/// loses its selection.
pub fn update(selection: *TextSelection, ui: *Ui) void {
    if (ui.pressed) selection.start(ui);
    const id = selection.id orelse return;
    const row = findRow(ui.commands, id) orelse return selection.clear();
    if (!std.mem.eql(u8, selection.line.text(), row.text[0..text_units.fitLen(row.text, LineEdit.max_len)])) return selection.clear();
    if (ui.active == id and !ui.pressed) edit_line.drag(ui, &selection.line, viewOf(row));
    if (ui.focus == null) for (ui.input.keys) |key| {
        if (selection.line.handleSelectionKey(key, ui.clipboard)) selection.showCaret(ui, row);
    };
    const range = selection.line.selection();
    ui.highlight(id, row.text[range.start..range.end]);
}

/// How far the row `id` stays scrolled while something in it is selected
/// or being selected; null when it may slide.
pub fn heldScroll(selection: *const TextSelection, ui: *const Ui, id: u32) ?f32 {
    if (selection.id != id) return null;
    if (ui.active != id and selection.line.selectedText().len == 0) return null;
    return @round(selection.line.scroll);
}

fn start(selection: *TextSelection, ui: *Ui) void {
    selection.clear();
    if (ui.active != null or ui.focus_request != null) return;
    const row = laid_out_text.rowAt(ui.commands, ui.input.pointer orelse return) orelse return;
    selection.id = row.id;
    selection.line.set(row.text);
    selection.line.scroll = row.scroll;
    edit_line.press(ui, &selection.line, viewOf(row));
    ui.active = row.id;
}

fn clear(selection: *TextSelection) void {
    selection.id = null;
    selection.line.clear();
}

fn showCaret(selection: *TextSelection, ui: *const Ui, row: laid_out_text.Row) void {
    const line = &selection.line;
    const caret_x = ui.measure.measure(row.face, row.size, line.beforeCaret()).width;
    line.scrollToCaret(caret_x, ui.measure.measure(row.face, row.size, line.text()).width, row.box.width);
}

fn viewOf(row: laid_out_text.Row) edit_line.View {
    return .{ .left = row.box.x, .width = row.box.width, .face = row.face, .size = row.size };
}

fn findRow(commands: []const zclay.RenderCommand, id: u32) ?laid_out_text.Row {
    for (commands) |*command| {
        if (command.id != id) continue;
        if (laid_out_text.row(command)) |row| return row;
    }
    return null;
}
