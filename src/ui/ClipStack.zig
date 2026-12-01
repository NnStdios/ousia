//! Nested clip rectangles: each clip inside another is cut to the outer
//! one, and ending it brings the outer one back. Clay sends a clip start
//! and end per clipping element, nested like the elements themselves
//! (only with its culling off: it culls starts but never ends).

const std = @import("std");
const renderer = @import("renderer");

const Rect = renderer.DrawList.Rect;

/// Plain data; starts with nothing clipped.
pub const ClipStack = @This();

/// Deepest nesting kept. Deeper clips are ignored (the content stays
/// within every outer clip), which no screen comes near.
const depth_max = 32;

rects: [depth_max]Rect = undefined,
len: usize = 0,
/// Clips started past `depth_max`, so their ends are matched.
ignored: usize = 0,

/// Starts clipping to `rect` within the current clip; returns the clip to use now.
pub fn push(stack: *ClipStack, rect: Rect) ?Rect {
    if (stack.len == depth_max) {
        stack.ignored += 1;
        return stack.current();
    }
    stack.rects[stack.len] = if (stack.current()) |outer| intersect(outer, rect) else rect;
    stack.len += 1;
    return stack.current();
}

/// Ends the innermost clip; returns the clip to use now, null for none.
pub fn pop(stack: *ClipStack) ?Rect {
    if (stack.ignored > 0) {
        stack.ignored -= 1;
    } else if (stack.len > 0) {
        stack.len -= 1;
    }
    return stack.current();
}

/// The clip in force, or null when nothing is clipped.
pub fn current(stack: *const ClipStack) ?Rect {
    return if (stack.len == 0) null else stack.rects[stack.len - 1];
}

/// Whether any of `box` shows: it overlaps the current clip, or `area`
/// (the screen) when nothing is clipped.
pub fn shows(stack: *const ClipStack, area: Rect, box: Rect) bool {
    const visible = stack.current() orelse area;
    return box.x < visible.x + visible.width and visible.x < box.x + box.width and
        box.y < visible.y + visible.height and visible.y < box.y + box.height;
}

/// The overlap of `a` and `b`; zero-sized where they do not overlap.
fn intersect(a: Rect, b: Rect) Rect {
    const left = @max(a.x, b.x);
    const top = @max(a.y, b.y);
    const right = @max(left, @min(a.x + a.width, b.x + b.width));
    const bottom = @max(top, @min(a.y + a.height, b.y + b.height));
    return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
}

test "a clip inside another is cut to it, and ending it restores the outer one" {
    var stack: ClipStack = .{};
    const outer: Rect = .{ .x = 0, .y = 100, .width = 500, .height = 300 };
    try std.testing.expectEqual(outer, stack.push(outer));
    const inner = stack.push(.{ .x = 400, .y = 50, .width = 200, .height = 100 });
    try std.testing.expectEqual(Rect{ .x = 400, .y = 100, .width = 100, .height = 50 }, inner);
    try std.testing.expectEqual(outer, stack.pop());
    try std.testing.expectEqual(null, stack.pop());
    try std.testing.expectEqual(null, stack.pop());
}

test "a box shows only where it overlaps the clip, or the area when nothing is clipped" {
    var stack: ClipStack = .{};
    const area: Rect = .{ .x = 0, .y = 0, .width = 800, .height = 600 };
    try std.testing.expect(stack.shows(area, .{ .x = 700, .y = 500, .width = 200, .height = 200 }));
    try std.testing.expect(!stack.shows(area, .{ .x = 0, .y = 600, .width = 10, .height = 10 }));
    _ = stack.push(.{ .x = 100, .y = 100, .width = 100, .height = 100 });
    try std.testing.expect(stack.shows(area, .{ .x = 150, .y = 50, .width = 10, .height = 60 }));
    try std.testing.expect(!stack.shows(area, .{ .x = 150, .y = 50, .width = 10, .height = 50 }));
    try std.testing.expect(!stack.shows(area, .{ .x = 300, .y = 150, .width = 10, .height = 10 }));
}

test "a clip wholly outside the outer one clips everything" {
    var stack: ClipStack = .{};
    _ = stack.push(.{ .x = 0, .y = 0, .width = 100, .height = 100 });
    const outside = stack.push(.{ .x = 200, .y = 300, .width = 50, .height = 50 }).?;
    try std.testing.expectEqual(0, outside.width);
    try std.testing.expectEqual(0, outside.height);
}

test "clips deeper than the stack keep the deepest kept clip and match their ends" {
    var stack: ClipStack = .{};
    for (0..depth_max) |i| _ = stack.push(.{ .x = @floatFromInt(i), .y = 0, .width = 1000, .height = 1000 });
    const deepest = stack.current();
    try std.testing.expectEqual(deepest, stack.push(.{ .x = 0, .y = 0, .width = 1, .height = 1 }));
    try std.testing.expectEqual(deepest, stack.pop());
    try std.testing.expect(!std.meta.eql(deepest, stack.pop()));
}
