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

const std = @import("std");
const testing = std.testing;
const zclay = @import("zclay");
const Clipboard = @import("../Clipboard.zig");
const TestUi = @import("TestUi.zig");
const layout = @import("layout.zig");

const TextScene = struct {
    const id: Ui.Id = .{ .name = "text" };
    const inside: [2]f32 = .{ 60, 15 };

    value: [512]u8 = undefined,
    len: usize = 0,

    fn declare(scene: *TextScene, ui: *Ui) void {
        layout.box(.{ .direction = .row, .gap = 20 })({
            if (textField(ui, id, scene.value[0..scene.len], null)) |kept| {
                @memcpy(scene.value[0..kept.len], kept);
                scene.len = kept.len;
            }
            layout.label(ui, "a label", .body);
        });
    }

    fn set(scene: *TextScene, value: []const u8) void {
        @memcpy(scene.value[0..value.len], value);
        scene.len = value.len;
    }

    fn textBox() zclay.BoundingBox {
        return zclay.getElementData(Ui.childId(id.element(), "text", 0)).bounding_box;
    }

    /// Fails unless the caret drawn last frame is within the field's text box.
    fn expectCaretInside(ui: *const Ui) !void {
        const caret = ui.measure.measure(ui.face, ui.theme.font_size, ui.edit.beforeCaret()).width - @round(ui.edit.scroll);
        try testing.expect(caret >= 0 and caret + ui.theme.caret_width <= textBox().width);
    }
};

test "a field scrolls so the caret stays inside it, wide and multi-byte text included" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: TextScene = .{};
    for ([_][]const u8{ "plain ascii text far too long for the field", "\u{3b1}\u{3b2}\u{3b3}\u{20ac}\u{4e00}\u{4e8c}\u{4e09}\u{3b1}\u{3b2}\u{3b3}\u{20ac}\u{4e00}\u{4e8c}\u{4e09}\u{4e00}\u{4e8c}" }) |value| {
        scene.set(value);
        fixture.frame(.{ .dt = 1 }, &scene, TextScene.declare);
        fixture.frame(.{ .pointer = TextScene.inside, .pointer_down = true }, &scene, TextScene.declare);
        fixture.frame(.{ .pointer = TextScene.inside }, &scene, TextScene.declare);
        try testing.expect(fixture.ui.hasFocus(TextScene.id.element()));
        fixture.frame(.{ .keys = &.{.end} }, &scene, TextScene.declare);
        try testing.expectEqual(value.len, fixture.ui.edit.caret);
        try testing.expect(fixture.ui.edit.scroll > 0);
        try TextScene.expectCaretInside(&fixture.ui);
        while (fixture.ui.edit.caret > 0) {
            fixture.frame(.{ .keys = &.{.left} }, &scene, TextScene.declare);
            try TextScene.expectCaretInside(&fixture.ui);
        }
        try testing.expectEqual(0, fixture.ui.edit.scroll);
        fixture.frame(.{ .keys = &.{.escape} }, &scene, TextScene.declare);
    }
}

test "a press places the caret, a drag past the edge scrolls and selects, and a double click takes a word" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var fake: Clipboard.Fake = .{};
    fixture.ui.clipboard = fake.clipboard();
    var scene: TextScene = .{};
    scene.set("one two three four five six seven");
    fixture.frame(.{}, &scene, TextScene.declare);
    const box = TextScene.textBox();
    const cell = fixture.ui.measure.measure(fixture.ui.face, fixture.ui.theme.font_size, "o").width;
    const on_two: [2]f32 = .{ box.x + 5 * cell, 15 };

    fixture.frame(.{ .pointer = on_two, .pointer_down = true }, &scene, TextScene.declare);
    fixture.frame(.{ .pointer = on_two }, &scene, TextScene.declare);
    try testing.expectEqual(5, fixture.ui.edit.caret);
    fixture.frame(.{ .pointer = on_two, .pointer_down = true }, &scene, TextScene.declare);
    fixture.frame(.{ .pointer = on_two, .pointer_down = true }, &scene, TextScene.declare);
    fixture.frame(.{ .pointer = on_two }, &scene, TextScene.declare);
    try testing.expectEqualStrings("two", fixture.ui.edit.selectedText());

    fixture.frame(.{ .pointer = on_two, .pointer_down = true, .dt = 1 }, &scene, TextScene.declare);
    for (0..200) |_| fixture.frame(.{ .pointer = .{ box.x + box.width + 40, 15 }, .pointer_down = true }, &scene, TextScene.declare);
    fixture.frame(.{ .pointer = .{ box.x + box.width + 40, 15 }, .keys = &.{.cut} }, &scene, TextScene.declare);
    try testing.expectEqualStrings("wo three four five six seven", fake.text());
    try testing.expectEqualStrings("one t", fixture.ui.edit.text());
}

test "a label's text is selected and copied, and pressing the field drops that" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var fake: Clipboard.Fake = .{};
    fixture.ui.clipboard = fake.clipboard();
    var scene: TextScene = .{};
    fixture.frame(.{}, &scene, TextScene.declare);
    const field_box = zclay.getElementData(TextScene.id.element()).bounding_box;
    const label_x = field_box.x + field_box.width + 20;

    fixture.frame(.{ .pointer = .{ label_x + 1, 8 }, .pointer_down = true }, &scene, TextScene.declare);
    fixture.frame(.{ .pointer = .{ label_x + 500, 8 }, .pointer_down = true }, &scene, TextScene.declare);
    fixture.frame(.{ .pointer = .{ label_x + 500, 8 }, .keys = &.{.copy} }, &scene, TextScene.declare);
    try testing.expectEqualStrings("a label", fake.text());
    fixture.frame(.{ .keys = &.{ .select_word_left, .copy } }, &scene, TextScene.declare);
    try testing.expectEqualStrings("a ", fake.text());

    fixture.frame(.{ .pointer = TextScene.inside, .pointer_down = true, .dt = 1 }, &scene, TextScene.declare);
    fixture.frame(.{ .pointer = TextScene.inside, .keys = &.{.copy} }, &scene, TextScene.declare);
    try testing.expectEqual(null, fixture.ui.selected.id);
    try testing.expectEqualStrings("a ", fake.text());
}
