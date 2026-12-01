//! Frames in neighbouring cells of an atlas. Holds no time of its own, so
//! one animation serves everything that plays it.

const std = @import("std");

/// Plain data.
pub const SpriteAnimation = @This();

pub const Mode = enum {
    /// Starts over after the last frame.
    loop,
    /// Stays on the last frame.
    once,
};

first_cell: u32,
/// At least 1.
frame_count: u32,
frames_per_second: f32,
mode: Mode = .loop,

/// The cell to show `seconds` after the animation began.
pub fn cellAt(animation: SpriteAnimation, seconds: f64) u32 {
    std.debug.assert(animation.frame_count > 0);
    const elapsed: f64 = @max(0, @floor(seconds * animation.frames_per_second));
    const count: f64 = @floatFromInt(animation.frame_count);
    const frame: u32 = switch (animation.mode) {
        .loop => @floor(@mod(elapsed, count)),
        .once => @floor(@min(elapsed, count - 1)),
    };
    return animation.first_cell + frame;
}

/// Whether a `once` animation has shown its last frame for its whole time.
pub fn isOver(animation: SpriteAnimation, seconds: f64) bool {
    return animation.mode == .once and seconds * animation.frames_per_second >= @as(f64, @floatFromInt(animation.frame_count));
}

test "a loop starts over and a single run stays at its end" {
    var animation: SpriteAnimation = .{ .first_cell = 8, .frame_count = 4, .frames_per_second = 10 };
    try std.testing.expectEqual(8, animation.cellAt(-1));
    try std.testing.expectEqual(8, animation.cellAt(0.05));
    try std.testing.expectEqual(11, animation.cellAt(0.35));
    try std.testing.expectEqual(8, animation.cellAt(0.45));
    animation.mode = .once;
    try std.testing.expectEqual(11, animation.cellAt(1e12));
    try std.testing.expect(!animation.isOver(0.35) and animation.isOver(0.4));
}
