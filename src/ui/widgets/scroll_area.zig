const std = @import("std");
const zclay = @import("zclay");
const Ui = @import("../Ui.zig");
const SmoothScroll = @import("../SmoothScroll.zig");
const layout = @import("layout.zig");

/// Opens a box that scrolls its children vertically, eased by `scroll`,
/// which the caller keeps across frames; the wheel scrolls it while the
/// pointer is over it. Close it as `layout.box`:
/// `scrollArea(ui, id, &scroll, .{ .height = .grow })({ ... })`. Scroll
/// areas inside scroll areas are not supported: the outer one takes the wheel.
pub inline fn scrollArea(ui: *Ui, id: Ui.Id, scroll: *SmoothScroll, options: layout.Box) fn (void) void {
    const element = id.element();
    advance(ui, element, scroll);
    var declaration = layout.declaration(options);
    declaration.id = element;
    // Whole pixels, so boxes and text (which snaps to pixels) move together.
    declaration.clip = .{ .vertical = true, .child_offset = .{ .x = 0, .y = -@round(scroll.position) } };
    return zclay.UI()(declaration);
}

/// The height of `item`, inside the scroll area `area` eased by `scroll`,
/// when it lies wholly outside what the area shows this frame; null when it
/// may show. Uses last frame's layout, moved by this frame's scrolling.
/// Declaring such an item as an empty box of that height and the same id
/// keeps the list's length without laying out rows nobody can see, which
/// is most of a long list's cost.
pub fn hiddenHeight(area: Ui.Id, scroll: *const SmoothScroll, item: Ui.Id) ?f32 {
    const view = zclay.getElementData(area.element());
    const found = zclay.getElementData(item.element());
    if (!view.found or !found.found) return null;
    const top = found.bounding_box.y - scroll.moved;
    const bottom = top + found.bounding_box.height;
    if (bottom >= view.bounding_box.y and top <= view.bounding_box.y + view.bounding_box.height) return null;
    return found.bounding_box.height;
}

/// Applies the wheel and eases `scroll` for this frame, against the
/// previous frame's content and view heights. Scrolling closes an open
/// drop-down, whose list would otherwise stay put while its box moves.
fn advance(ui: *Ui, element: zclay.ElementId, scroll: *SmoothScroll) void {
    const data = zclay.getScrollContainerData(element);
    const limit = if (data.found) data.content_dimensions.h - data.scroll_container_dimensions.h else 0;
    const before = scroll.position;
    defer scroll.moved = @round(scroll.position) - @round(before);
    if (ui.pointerOver(element)) {
        const notches = ui.takeWheel();
        if (notches != 0) {
            scroll.scrollBy(-notches * ui.theme.scroll_step, limit);
            ui.popup = null;
        }
    }
    scroll.clamp(limit);
    scroll.update(ui.input.dt);
}

const testing = std.testing;
const TestUi = @import("TestUi.zig");

const ScrollScene = struct {
    scroll: SmoothScroll = .{},

    fn declare(scene: *ScrollScene, ui: *Ui) void {
        scrollArea(ui, .{ .name = "list" }, &scene.scroll, .{ .width = .{ .fixed = 200 }, .height = .{ .fixed = 100 } })({
            for (0..20) |_| layout.box(.{ .width = .{ .fixed = 200 }, .height = .{ .fixed = 30 } })({});
        });
    }
};

test "the wheel scrolls an area towards its end, stopping there, and not while the pointer is outside" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: ScrollScene = .{};
    fixture.frame(.{}, &scene, ScrollScene.declare);
    const inside = TestUi.centerOf(Ui.Id.element(.{ .name = "list" }));

    fixture.frame(.{ .pointer = inside, .wheel = .{ 0, -1 } }, &scene, ScrollScene.declare);
    try testing.expectEqual(fixture.ui.theme.scroll_step, scene.scroll.target);
    try testing.expect(scene.scroll.position > 0 and scene.scroll.position < scene.scroll.target);

    fixture.frame(.{ .pointer = inside, .wheel = .{ 0, -100 } }, &scene, ScrollScene.declare);
    try testing.expectEqual(20 * 30 - 100, scene.scroll.target);

    fixture.frame(.{ .pointer = .{ 1200, 700 }, .wheel = .{ 0, 100 } }, &scene, ScrollScene.declare);
    try testing.expectEqual(20 * 30 - 100, scene.scroll.target);
}

const LongScene = struct {
    const rows = 50;
    const row_height = 30;
    const area: Ui.Id = .{ .name = "long" };

    scroll: SmoothScroll = .{},
    hidden: [rows]bool = @splat(false),

    fn row(i: usize) Ui.Id {
        return .{ .name = "row", .index = @intCast(i) };
    }

    fn declare(scene: *LongScene, ui: *Ui) void {
        scrollArea(ui, area, &scene.scroll, .{ .width = .{ .fixed = 200 }, .height = .{ .fixed = 100 } })({
            for (0..rows) |i| {
                const hidden = hiddenHeight(area, &scene.scroll, row(i));
                scene.hidden[i] = hidden != null;
                layout.box(.{ .id = row(i), .width = .{ .fixed = 200 }, .height = .{ .fixed = hidden orelse row_height } })({});
            }
        });
    }

    fn hiddenCount(scene: *const LongScene) usize {
        return std.mem.count(bool, &scene.hidden, &.{true});
    }

    /// Fails if a row this frame's layout shows was declared hidden.
    fn expectShownRowsDeclared(scene: *const LongScene) !void {
        const view = zclay.getElementData(area.element()).bounding_box;
        for (0..rows) |i| {
            const box = zclay.getElementData(row(i).element()).bounding_box;
            const shows = box.y + box.height > view.y and box.y < view.y + view.height;
            if (shows) try testing.expect(!scene.hidden[i]);
        }
    }
};

test "rows outside a scroll area's view are hidden, keeping their height, and never while they show" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: LongScene = .{};
    fixture.frame(.{}, &scene, LongScene.declare);
    try testing.expectEqual(0, scene.hiddenCount());
    fixture.frame(.{}, &scene, LongScene.declare);
    // A 100 high view shows rows 0..3, the fourth only by its top edge.
    try testing.expectEqual(LongScene.rows - 4, scene.hiddenCount());

    const inside = TestUi.centerOf(LongScene.area.element());
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    for (0..400) |_| {
        const notches: f32 = @floatFromInt(random.intRangeAtMost(i32, -3, 3));
        fixture.frame(.{ .pointer = inside, .wheel = .{ 0, notches } }, &scene, LongScene.declare);
        try scene.expectShownRowsDeclared();
        try testing.expect(scene.hiddenCount() >= LongScene.rows - 5);
    }
    for (0..200) |_| fixture.frame(.{ .pointer = inside, .wheel = .{ 0, -1 } }, &scene, LongScene.declare);
    try testing.expectEqual(LongScene.rows * LongScene.row_height - 100, scene.scroll.position);
    try testing.expect(!scene.hidden[LongScene.rows - 1]);
    try testing.expect(scene.hidden[0]);
}

test "scrolling an area closes an open drop-down" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: ScrollScene = .{};
    fixture.frame(.{}, &scene, ScrollScene.declare);
    const inside = TestUi.centerOf(Ui.Id.element(.{ .name = "list" }));
    fixture.ui.popup = 1;
    fixture.frame(.{ .pointer = inside }, &scene, ScrollScene.declare);
    try testing.expectEqual(1, fixture.ui.popup);
    fixture.frame(.{ .pointer = inside, .wheel = .{ 0, -1 } }, &scene, ScrollScene.declare);
    try testing.expectEqual(null, fixture.ui.popup);
}
