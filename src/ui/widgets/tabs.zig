const std = @import("std");
const zclay = @import("zclay");
const Ui = @import("../Ui.zig");
const layout = @import("layout.zig");

/// A row of tabs, one per label; pressing one selects it. True when
/// `selected` changed. `labels` must stay valid until `end`.
pub fn tabs(ui: *Ui, id: Ui.Id, selected: *usize, labels: []const []const u8) bool {
    const theme = &ui.theme;
    const before = selected.*;
    const row = id.element();
    zclay.UI()(.{ .id = row, .layout = .{ .child_gap = 2 } })({
        for (labels, 0..) |text, i| {
            const element = Ui.childId(row, "tab", @intCast(i));
            if (ui.press(element)) selected.* = i;
            const is_selected = selected.* == i;
            zclay.UI()(.{
                .id = element,
                .layout = .{
                    .sizing = .{ .h = .fixed(theme.control_height) },
                    .padding = .axes(0, theme.control_padding + 4),
                    .child_alignment = .center,
                },
                .background_color = if (is_selected) theme.accent else if (ui.hovered(element)) theme.control_hovered else theme.control,
                .corner_radius = .all(theme.control_radius),
            })({
                layout.coloredText(ui, text, theme.font_size, if (is_selected) theme.text_on_accent else theme.text);
            });
        }
    });
    return selected.* != before;
}

const testing = std.testing;
const TestUi = @import("TestUi.zig");

const TabsScene = struct {
    selected: usize = 0,

    fn declare(scene: *TabsScene, ui: *Ui) void {
        _ = tabs(ui, .{ .name = "tabs" }, &scene.selected, &.{ "Video", "Mouse", "Movement" });
    }
};

test "pressing a tab selects it" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: TabsScene = .{};
    fixture.frame(.{}, &scene, TabsScene.declare);
    const tabs_box = fixture.box(.{ .name = "tabs" });
    const y = tabs_box.y + tabs_box.height / 2;
    fixture.frame(.{ .pointer = .{ tabs_box.x + tabs_box.width - 4, y }, .pointer_down = true }, &scene, TabsScene.declare);
    try testing.expectEqual(2, scene.selected);
}
