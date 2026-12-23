const std = @import("std");
const Ui = @import("../Ui.zig");
const field = @import("field.zig");

/// The numbers a field accepts.
pub const Limits = struct {
    min: ?f64 = null,
    max: ?f64 = null,
    /// Refuses numbers with a fraction.
    integer: bool = false,
};

/// A field for typing `value`: press it to edit, Enter or Tab or a press
/// elsewhere keeps the number, Escape drops it. A number `parse` refuses
/// shows in the invalid colour; Enter then keeps editing, and a press
/// elsewhere drops it. True when `value` changed.
pub fn numberField(ui: *Ui, id: Ui.Id, value: *f64, limits: Limits) bool {
    const element = id.element();
    const event = field.input(ui, element, format(ui, value.*, limits));
    const typed = if (ui.hasFocus(element)) parse(ui.edit.text(), limits) else value.*;
    var changed = false;
    switch (event) {
        .none => {},
        .cancel => ui.focus = null,
        .commit => if (typed) |number| {
            changed = number != value.*;
            value.* = number;
            ui.focus = null;
        } else if (ui.pressed) {
            ui.focus = null;
        },
    }
    const invalid = ui.hasFocus(element) and typed == null;
    field.draw(ui, element, format(ui, value.*, limits), ui.theme.field_width, invalid);
    return changed;
}

/// The number `text` holds, or null when it is not one, is not whole
/// for an integer field, or is outside the limits.
pub fn parse(text: []const u8, limits: Limits) ?f64 {
    const trimmed = std.mem.trim(u8, text, " ");
    const number = std.fmt.parseFloat(f64, trimmed) catch return null;
    if (!std.math.isFinite(number)) return null;
    if (limits.integer and @floor(number) != number) return null;
    if (limits.min) |min| if (number < min) return null;
    if (limits.max) |max| if (number > max) return null;
    return number;
}

fn format(ui: *Ui, value: f64, limits: Limits) []const u8 {
    if (limits.integer and @abs(value) < 1e15) return ui.print("{d}", .{@as(i64, @intFromFloat(value))});
    return ui.print("{d}", .{value});
}

const testing = std.testing;
const TestUi = @import("TestUi.zig");

test "numbers parse within the limits, and the rest are refused" {
    const limits: Limits = .{ .min = -10, .max = 100 };
    try testing.expectEqual(42.5, parse("42.5", limits));
    try testing.expectEqual(-10, parse(" -10 ", limits));
    try testing.expectEqual(100, parse("1e2", limits));
    try testing.expectEqual(null, parse("100.01", limits));
    try testing.expectEqual(null, parse("-11", limits));
    try testing.expectEqual(null, parse("", limits));
    try testing.expectEqual(null, parse("12abc", limits));
    try testing.expectEqual(null, parse("nan", .{}));
    try testing.expectEqual(null, parse("inf", .{}));
    try testing.expectEqual(null, parse("2.5", .{ .integer = true }));
    try testing.expectEqual(3, parse("3", .{ .integer = true }));
}

const NumberScene = struct {
    value: f64 = 7,
    changes: u32 = 0,

    fn declare(scene: *NumberScene, ui: *Ui) void {
        if (numberField(ui, .{ .name = "number" }, &scene.value, .{ .min = 0, .max = 50, .integer = true })) scene.changes += 1;
    }
};

test "a number field edits on press, refuses out-of-range numbers, and keeps one in range" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: NumberScene = .{};
    const number: Ui.Id = .{ .name = "number" };
    fixture.frame(.{}, &scene, NumberScene.declare);
    const center = TestUi.centerOf(number.element());
    fixture.frame(.{ .pointer = center, .pointer_down = true }, &scene, NumberScene.declare);
    fixture.frame(.{ .pointer = center }, &scene, NumberScene.declare);
    try testing.expect(fixture.ui.hasFocus(number.element()));
    try testing.expectEqualStrings("7", fixture.ui.edit.text());

    fixture.frame(.{ .pointer = center, .text = "5", .keys = &.{.enter} }, &scene, NumberScene.declare);
    try testing.expectEqual(7, scene.value);
    try testing.expect(fixture.ui.hasFocus(number.element()));

    fixture.frame(.{ .pointer = center, .keys = &.{ .backspace, .backspace } }, &scene, NumberScene.declare);
    fixture.frame(.{ .pointer = center, .text = "42", .keys = &.{.enter} }, &scene, NumberScene.declare);
    try testing.expectEqual(42, scene.value);
    try testing.expectEqual(1, scene.changes);
    try testing.expectEqual(null, fixture.ui.focus);
}

test "escape drops the edit, and a press elsewhere keeps a valid one and drops an invalid one" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: NumberScene = .{};
    const number: Ui.Id = .{ .name = "number" };
    fixture.frame(.{}, &scene, NumberScene.declare);
    const center = TestUi.centerOf(number.element());
    // A second apart, so two of them are no double click.
    const focus: [2]Ui.Input = .{ .{ .pointer = center, .pointer_down = true, .dt = 1 }, .{ .pointer = center } };

    for (focus) |input| fixture.frame(input, &scene, NumberScene.declare);
    fixture.frame(.{ .pointer = center, .text = "1", .keys = &.{.escape} }, &scene, NumberScene.declare);
    try testing.expectEqual(7, scene.value);
    try testing.expectEqual(null, fixture.ui.focus);

    const away: Ui.Input = .{ .pointer = .{ 1200, 700 }, .pointer_down = true };
    for (focus) |input| fixture.frame(input, &scene, NumberScene.declare);
    fixture.frame(.{ .pointer = center, .text = "3" }, &scene, NumberScene.declare);
    fixture.frame(away, &scene, NumberScene.declare);
    try testing.expectEqual(7, scene.value);
    try testing.expectEqual(null, fixture.ui.focus);

    fixture.frame(.{ .pointer = .{ 1200, 700 } }, &scene, NumberScene.declare);
    for (focus) |input| fixture.frame(input, &scene, NumberScene.declare);
    fixture.frame(.{ .pointer = center, .keys = &.{.backspace} }, &scene, NumberScene.declare);
    fixture.frame(.{ .pointer = center, .text = "9" }, &scene, NumberScene.declare);
    fixture.frame(away, &scene, NumberScene.declare);
    try testing.expectEqual(9, scene.value);
    try testing.expectEqual(null, fixture.ui.focus);
}
