//! A scroll position that eases towards its target, at the same pace at
//! any frame rate. Positions are pixels from the start of the content.

const std = @import("std");

/// Plain data.
pub const SmoothScroll = @This();

/// How fast the position closes in, per second: after `1 / rate` seconds
/// about a third of the distance remains.
pub const default_rate = 20;

/// Distance, in pixels, below which the position jumps to the target.
const snap_distance = 0.5;

/// Where scrolling is heading.
target: f32 = 0,
/// Where the content is drawn this frame.
position: f32 = 0,
rate: f32 = default_rate,
/// How far the content moved this frame, in whole pixels; `widgets.scrollArea` sets it.
moved: f32 = 0,

/// Moves the target by `delta`, kept within 0..`limit`.
pub fn scrollBy(scroll: *SmoothScroll, delta: f32, limit: f32) void {
    scroll.target = std.math.clamp(scroll.target + delta, 0, @max(limit, 0));
}

/// Moves target and position together, without easing; for content that
/// grew in front of what is shown.
pub fn shift(scroll: *SmoothScroll, delta: f32) void {
    scroll.target += delta;
    scroll.position += delta;
}

/// Keeps target and position within 0..`limit`, for content that shrank.
pub fn clamp(scroll: *SmoothScroll, limit: f32) void {
    const top = @max(limit, 0);
    scroll.target = std.math.clamp(scroll.target, 0, top);
    scroll.position = std.math.clamp(scroll.position, 0, top);
}

/// Advances the position `dt` seconds towards the target.
pub fn update(scroll: *SmoothScroll, dt: f32) void {
    const remaining = @exp(-scroll.rate * dt);
    scroll.position = scroll.target + (scroll.position - scroll.target) * remaining;
    if (@abs(scroll.target - scroll.position) < snap_distance) scroll.position = scroll.target;
}

test "easing covers the same distance whatever the frame rate" {
    var coarse: SmoothScroll = .{};
    var fine: SmoothScroll = .{};
    coarse.scrollBy(1000, 2000);
    fine.scrollBy(1000, 2000);
    coarse.update(0.05);
    for (0..10) |_| fine.update(0.005);
    try std.testing.expectApproxEqAbs(coarse.position, fine.position, 0.01);
    try std.testing.expect(coarse.position > 0 and coarse.position < 1000);
}

test "the target stays in range and the position settles on it" {
    var scroll: SmoothScroll = .{};
    scroll.scrollBy(500, 300);
    try std.testing.expectEqual(300, scroll.target);
    scroll.scrollBy(-1000, 300);
    try std.testing.expectEqual(0, scroll.target);
    scroll.scrollBy(100, 300);
    for (0..100) |_| scroll.update(1.0 / 60.0);
    try std.testing.expectEqual(100, scroll.position);
    scroll.clamp(40);
    try std.testing.expectEqual(40, scroll.target);
    try std.testing.expectEqual(40, scroll.position);
}
