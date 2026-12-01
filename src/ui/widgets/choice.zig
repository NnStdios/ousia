const std = @import("std");
const zclay = @import("zclay");
const Ui = @import("../Ui.zig");
const layout = @import("layout.zig");

/// The open list; one at a time, so these names never clash.
const list_name = "ui_choice_list";
const item_name = "ui_choice_item";

/// Nerd Font's chevron-down, in the bundled font.
const open_mark = "\u{f078}";

/// A drop-down showing `labels[selected]`: pressing it opens the list
/// under it, pressing an item picks it and closes the list, and pressing
/// anywhere else closes it unchanged. True when `selected` changed.
/// `labels` must stay valid until `end`.
pub fn choice(ui: *Ui, id: Ui.Id, selected: *usize, labels: []const []const u8) bool {
    const element = id.element();
    const theme = &ui.theme;
    const is_open = ui.popup == element.id;
    const before = selected.*;
    if (ui.press(element)) ui.popup_request = if (is_open) null else element.id;
    if (is_open) pickItem(ui, element, selected, labels.len);

    zclay.UI()(.{
        .id = element,
        .layout = .{
            .sizing = .{ .w = .fixed(theme.choice_width), .h = .fixed(theme.control_height) },
            .padding = .axes(0, theme.control_padding),
            .child_alignment = .{ .y = .center },
            .child_gap = theme.gap,
        },
        .background_color = if (ui.hovered(element) or is_open) theme.control_hovered else theme.control,
        .corner_radius = .all(theme.control_radius),
    })({
        const shown = if (selected.* < labels.len) labels[selected.*] else "";
        layout.scrollingText(ui, Ui.childId(element, "text", 0), shown, theme.font_size, theme.text, ui.hovered(element) and !is_open);
        layout.coloredText(ui, open_mark, theme.small_font_size, theme.text_dim);
    });
    if (is_open) declareList(ui, element, selected.*, labels);
    return selected.* != before;
}

/// Picks the item under a press, or keeps the list open for a press on
/// the list between items.
fn pickItem(ui: *Ui, element: zclay.ElementId, selected: *usize, count: usize) void {
    if (!ui.pressed) return;
    if (ui.pointerOver(.ID(list_name))) ui.popup_request = element.id;
    for (0..count) |i| {
        if (ui.press(.IDI(item_name, @intCast(i)))) {
            selected.* = i;
            ui.popup_request = null;
        }
    }
}

fn declareList(ui: *Ui, element: zclay.ElementId, selected: usize, labels: []const []const u8) void {
    const theme = &ui.theme;
    zclay.UI()(.{
        .id = .ID(list_name),
        .floating = .{
            .attach_to = .to_element_with_id,
            .parentId = element.id,
            .attach_points = .{ .element = .left_top, .parent = .left_bottom },
            .offset = .{ .x = 0, .y = 4 },
            .z_index = 150,
        },
        .layout = .{
            .direction = .top_to_bottom,
            .sizing = .{ .w = .fixed(theme.choice_width) },
            .padding = .all(4),
        },
        .background_color = theme.panel,
        .corner_radius = .all(theme.control_radius),
        .border = .{ .color = theme.panel_border, .width = .outside(theme.border_width) },
    })({
        for (labels, 0..) |text, i| {
            const item: zclay.ElementId = .IDI(item_name, @intCast(i));
            zclay.UI()(.{
                .id = item,
                .layout = .{
                    .sizing = .{ .w = .grow, .h = .fixed(theme.control_height) },
                    .padding = .axes(0, theme.control_padding - 4),
                    .child_alignment = .{ .y = .center },
                },
                .background_color = if (ui.hovered(item)) theme.control_hovered else .{ 0, 0, 0, 0 },
                .corner_radius = .all(theme.control_radius - 2),
            })({
                const color = if (i == selected) theme.accent else theme.text;
                layout.scrollingText(ui, Ui.childId(item, "text", 0), text, theme.font_size, color, ui.hovered(item));
            });
        }
    });
}

const testing = std.testing;
const TestUi = @import("TestUi.zig");

const ChoiceScene = struct {
    selected: usize = 0,
    changes: u32 = 0,

    fn declare(scene: *ChoiceScene, ui: *Ui) void {
        if (choice(ui, .{ .name = "mode" }, &scene.selected, &.{ "windowed", "borderless", "fullscreen" })) scene.changes += 1;
    }
};

fn click(fixture: *TestUi, scene: *ChoiceScene, at: [2]f32) void {
    fixture.frame(.{ .pointer = at, .pointer_down = true }, scene, ChoiceScene.declare);
    fixture.frame(.{ .pointer = at }, scene, ChoiceScene.declare);
}

test "a choice opens on press, picks the pressed item, and closes" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: ChoiceScene = .{};
    const mode: Ui.Id = .{ .name = "mode" };
    fixture.frame(.{}, &scene, ChoiceScene.declare);
    click(&fixture, &scene, TestUi.centerOf(mode.element()));
    try testing.expectEqual(mode.element().id, fixture.ui.popup);

    click(&fixture, &scene, TestUi.centerOf(.IDI(item_name, 2)));
    try testing.expectEqual(2, scene.selected);
    try testing.expectEqual(1, scene.changes);
    try testing.expectEqual(null, fixture.ui.popup);
}

test "pressing outside an open choice closes it unchanged, and pressing it again closes it too" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: ChoiceScene = .{ .selected = 1 };
    const mode: Ui.Id = .{ .name = "mode" };
    fixture.frame(.{}, &scene, ChoiceScene.declare);
    const center = TestUi.centerOf(mode.element());

    click(&fixture, &scene, center);
    click(&fixture, &scene, .{ 1200, 700 });
    try testing.expectEqual(null, fixture.ui.popup);

    click(&fixture, &scene, center);
    try testing.expect(fixture.ui.popup != null);
    click(&fixture, &scene, center);
    try testing.expectEqual(null, fixture.ui.popup);
    try testing.expectEqual(1, scene.selected);
    try testing.expectEqual(0, scene.changes);
}

const LongScene = struct {
    selected: usize = 0,

    fn declare(scene: *LongScene, ui: *Ui) void {
        _ = choice(ui, .{ .name = "long" }, &scene.selected, &.{"a label far too long to fit in a closed drop-down"});
    }
};

test "a label too long for the drop-down is clipped inside it" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: LongScene = .{};
    fixture.frame(.{}, &scene, LongScene.declare);
    fixture.frame(.{}, &scene, LongScene.declare);
    const outer = fixture.box(.{ .name = "long" });
    const text = zclay.getElementData(Ui.childId(Ui.Id.element(.{ .name = "long" }), "text", 0));
    try testing.expect(text.found);
    try testing.expectEqual(fixture.ui.theme.choice_width, outer.width);
    try testing.expect(text.bounding_box.width > 0);
    try testing.expect(text.bounding_box.x + text.bounding_box.width <= outer.x + outer.width - @as(f32, @floatFromInt(fixture.ui.theme.control_padding)));
}
