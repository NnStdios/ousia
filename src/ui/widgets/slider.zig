const std = @import("std");
const zclay = @import("zclay");
const Ui = @import("../Ui.zig");
const layout = @import("layout.zig");

/// The values a slider runs over.
pub const Range = struct {
    min: f64,
    max: f64,
    /// Values snap to `min` plus whole steps; null for any value.
    step: ?f64 = null,
    /// Each doubling, counted in steps from `min`, gets the same room; needs a step.
    logarithmic: bool = false,

    /// Doublings from `min` to `value`, counted from one step.
    fn doublings(range: Range, value: f64) f64 {
        return @log2(1 + (value - range.min) / range.step.?);
    }
};

/// Most decimals `decimals` gives.
const decimals_max = 6;

/// A slider for `value` over `range`: press anywhere on the track to jump
/// there, and drag, even off the track, until release. Shows no number;
/// pair it with a number field for that. True when the value changed.
pub fn slider(ui: *Ui, id: Ui.Id, value: *f64, range: Range) bool {
    const element = id.element();
    const theme = &ui.theme;
    _ = ui.press(element);
    var changed = false;
    if (ui.isActive(element) and ui.input.pointer_down) {
        const data = zclay.getElementData(element);
        if (ui.input.pointer) |pointer| if (data.found) {
            const box = data.bounding_box;
            const dragged = valueAt(fractionAt(pointer[0], box.x, box.width, theme.slider_knob), range);
            changed = dragged != value.*;
            value.* = dragged;
        };
    }

    const hovered = ui.hovered(element) or ui.isActive(element);
    const travel = theme.slider_width - theme.slider_knob;
    const filled: f32 = @floatCast(fraction(value.*, range) * travel);
    zclay.UI()(.{
        .id = element,
        .layout = .{
            .sizing = .{ .w = .fixed(theme.slider_width), .h = .fixed(theme.control_height) },
            .child_alignment = .{ .y = .center },
        },
    })({
        track(theme.slider_track, .{ .fixed = filled }, if (hovered) theme.accent_hovered else theme.accent);
        zclay.UI()(.{
            .layout = .{ .sizing = .{ .w = .fixed(theme.slider_knob), .h = .fixed(theme.slider_knob) } },
            .background_color = theme.knob,
            .corner_radius = .all(theme.slider_knob / 2),
        })({});
        track(theme.slider_track, .grow, if (hovered) theme.control_hovered else theme.control);
    });
    return changed;
}

fn track(thickness: f32, width: layout.Size, color: [4]f32) void {
    zclay.UI()(.{
        .layout = .{ .sizing = .{
            .w = switch (width) {
                .fixed => |pixels| .fixed(pixels),
                else => .grow,
            },
            .h = .fixed(thickness),
        } },
        .background_color = color,
        .corner_radius = .all(thickness / 2),
    })({});
}

/// `value` within the range, moved to the nearest step and rounded to the
/// step's decimals, so `0.1 * 3` gives the double nearest 0.3.
pub fn snap(value: f64, range: Range) f64 {
    const clamped = std.math.clamp(value, range.min, range.max);
    const step = range.step orelse return clamped;
    if (step <= 0) return clamped;
    const stepped = range.min + @round((clamped - range.min) / step) * step;
    const scale = std.math.pow(f64, 10, @floatFromInt(decimals(range)));
    return std.math.clamp(@round(stepped * scale) / scale, range.min, range.max);
}

/// Where `value` sits along the range, 0 at `min` and 1 at `max`.
pub fn fraction(value: f64, range: Range) f64 {
    if (range.max <= range.min) return 0;
    if (range.logarithmic) {
        const clamped = std.math.clamp(value, range.min, range.max);
        return range.doublings(clamped) / range.doublings(range.max);
    }
    return std.math.clamp((value - range.min) / (range.max - range.min), 0, 1);
}

/// The snapped value at `at` (0 to 1) along the range.
pub fn valueAt(at: f64, range: Range) f64 {
    const along = std.math.clamp(at, 0, 1);
    if (range.logarithmic) {
        const steps = @exp2(along * range.doublings(range.max)) - 1;
        return snap(range.min + steps * range.step.?, range);
    }
    return snap(range.min + along * (range.max - range.min), range);
}

/// Where the pointer at `x` puts the knob's centre along a track `width`
/// pixels wide starting at `left`, 0 to 1; the knob's centre travels from
/// half a knob in from each end.
pub fn fractionAt(x: f32, left: f32, width: f32, knob: f32) f64 {
    const travel = width - knob;
    if (travel <= 0) return 0;
    return std.math.clamp((x - left - knob / 2) / travel, 0, 1);
}

/// Decimals that show every step exactly, or 2 without a step.
pub fn decimals(range: Range) usize {
    const step = range.step orelse return 2;
    var scaled = step;
    for (0..decimals_max) |places| {
        if (@abs(scaled - @round(scaled)) < 1e-9 * @max(1, scaled)) return places;
        scaled *= 10;
    }
    return decimals_max;
}

const testing = std.testing;
const TestUi = @import("TestUi.zig");

test "values snap to whole steps from min and stay within the range" {
    const range: Range = .{ .min = 1, .max = 10, .step = 2 };
    try testing.expectEqual(1, snap(1.9, range));
    try testing.expectEqual(3, snap(2.1, range));
    try testing.expectEqual(9, snap(9.5, range));
    try testing.expectEqual(10, snap(10.5, range));
    try testing.expectEqual(1, snap(-50, range));
    try testing.expectEqual(4.25, snap(4.25, .{ .min = 0, .max = 5 }));
    try testing.expectEqual(0.3, snap(0.31, .{ .min = 0, .max = 1, .step = 0.1 }));
    try testing.expectEqual(0.035, snap(0.0351, .{ .min = 0, .max = 1, .step = 0.001 }));
}

test "value and position map to each other, clamped at the ends" {
    const range: Range = .{ .min = -20, .max = 20 };
    try testing.expectEqual(0.5, fraction(0, range));
    try testing.expectEqual(0, fraction(-100, range));
    try testing.expectEqual(1, fraction(100, range));
    try testing.expectEqual(0, fraction(3, .{ .min = 5, .max = 5 }));
    try testing.expectEqual(-20, valueAt(-0.5, range));
    try testing.expectEqual(10, valueAt(0.75, range));
    try testing.expectEqual(20, valueAt(2, range));

    try testing.expectEqual(0, fractionAt(105, 100, 220, 20));
    try testing.expectEqual(0.5, fractionAt(210, 100, 220, 20));
    try testing.expectEqual(1, fractionAt(400, 100, 220, 20));
    try testing.expectEqual(0, fractionAt(50, 100, 220, 20));
}

test "a logarithmic range reaches both ends and gives small values as much room as large ones" {
    const range: Range = .{ .min = 0, .max = 1 << 20, .step = 64, .logarithmic = true };
    try testing.expectEqual(0, valueAt(0, range));
    try testing.expectEqual(1 << 20, valueAt(1, range));
    try testing.expectEqual(0, fraction(0, range));
    try testing.expectEqual(1, fraction(1 << 20, range));
    try testing.expectApproxEqAbs(8192, valueAt(0.5, range), 128);
    for ([_]f64{ 0, 64, 4096, 65536, 1 << 20 }) |value| {
        try testing.expectEqual(value, valueAt(fraction(value, range), range));
    }
    // No pixel of the track moves a value by more than a tenth.
    var at: f64 = 0.3;
    while (at < 1) : (at += 0.005) {
        try testing.expect(valueAt(at + 0.005, range) < valueAt(at, range) * 1.1);
    }
}

test "the value shows as many decimals as its step needs" {
    try testing.expectEqual(0, decimals(.{ .min = 0, .max = 10, .step = 1 }));
    try testing.expectEqual(0, decimals(.{ .min = 0, .max = 1000, .step = 50 }));
    try testing.expectEqual(1, decimals(.{ .min = 0, .max = 1, .step = 0.1 }));
    try testing.expectEqual(2, decimals(.{ .min = 0, .max = 1, .step = 0.25 }));
    try testing.expectEqual(3, decimals(.{ .min = 0, .max = 1, .step = 0.005 }));
    try testing.expectEqual(2, decimals(.{ .min = 0, .max = 1 }));
}

const SliderScene = struct {
    value: f64 = 0,
    changes: u32 = 0,

    fn declare(scene: *SliderScene, ui: *Ui) void {
        if (slider(ui, .{ .name = "slider" }, &scene.value, .{ .min = 0, .max = 100, .step = 1 })) scene.changes += 1;
    }
};

test "a slider jumps to the press, keeps dragging off its track, and lets go on release" {
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    var scene: SliderScene = .{};
    fixture.frame(.{}, &scene, SliderScene.declare);
    const box = fixture.box(.{ .name = "slider" });
    const middle_y = box.y + box.height / 2;

    fixture.frame(.{ .pointer = .{ box.x + box.width / 2, middle_y }, .pointer_down = true }, &scene, SliderScene.declare);
    try testing.expectEqual(50, scene.value);
    fixture.frame(.{ .pointer = .{ box.x + box.width + 300, middle_y + 200 }, .pointer_down = true }, &scene, SliderScene.declare);
    try testing.expectEqual(100, scene.value);
    fixture.frame(.{ .pointer = .{ box.x - 300, middle_y + 200 }, .pointer_down = true }, &scene, SliderScene.declare);
    try testing.expectEqual(0, scene.value);
    try testing.expectEqual(3, scene.changes);

    fixture.frame(.{ .pointer = .{ box.x - 300, middle_y + 200 } }, &scene, SliderScene.declare);
    fixture.frame(.{ .pointer = .{ box.x + box.width / 2, middle_y } }, &scene, SliderScene.declare);
    try testing.expectEqual(0, scene.value);
    fixture.frame(.{ .pointer = .{ box.x - 300, middle_y }, .pointer_down = true }, &scene, SliderScene.declare);
    fixture.frame(.{ .pointer = .{ box.x + box.width / 2, middle_y }, .pointer_down = true }, &scene, SliderScene.declare);
    try testing.expectEqual(0, scene.value);
}
