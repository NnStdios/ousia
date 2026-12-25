//! Which of two boxes is behind the other, as an eye sees them: known
//! wherever the plane of a side of one has the other past it, also when they
//! are as far away as each other.

const std = @import("std");
const core = @import("core");
const DrawList = @import("../DrawList.zig");

const Vec3 = core.math.Vec3;
const Mat4 = core.math.Mat4;
const OrientedBox = DrawList.OrientedBox;

/// How far into each other, m, boxes may be and still count as only touching.
const slack = 1e-3;

/// Whether nothing of `a` is before `b` (`first`), or of `b` before `a`
/// (`second`), seen from `eye`; null when no side's plane parts them. All in one space.
pub fn behind(a: OrientedBox, b: OrientedBox, eye: Vec3) ?enum { first, second } {
    const by_a = widestGap(a, b, eye);
    const by_b = widestGap(b, a, eye);
    if (@max(by_a.gap, by_b.gap) < -slack) return null;
    // The eye is on one side of the plane, and what is on the other is behind.
    if (by_a.gap >= by_b.gap) return if (by_a.eye_past) .first else .second;
    return if (by_b.eye_past) .second else .first;
}

/// `box` placed by `transform`, which only turns, moves, and scales evenly.
pub fn placed(box: OrientedBox, transform: Mat4) OrientedBox {
    var result: OrientedBox = .{ .center = transform.transformPoint(box.center), .half_axes = undefined };
    for (&result.half_axes, box.half_axes) |*to, from| to.* = transform.transformDir(from);
    return result;
}

/// The side of `box` that `other` is farthest past, by `gap`, negative when
/// it reaches back over it, and whether `eye` is past it too.
fn widestGap(box: OrientedBox, other: OrientedBox, eye: Vec3) struct { gap: f32, eye_past: bool } {
    var widest: f32 = -std.math.inf(f32);
    var eye_past = false;
    for (0..3) |i| {
        const reach = box.half_axes[i].length();
        const normal = acrossSide(box, i) orelse continue;
        const to_other = other.center.sub(box.center).dot(normal);
        var other_reach: f32 = 0;
        for (other.half_axes) |half| other_reach += @abs(half.dot(normal));
        const gap = @abs(to_other) - reach - other_reach;
        if (gap <= widest) continue;
        widest = gap;
        const to_eye = eye.sub(box.center).dot(normal);
        eye_past = (if (to_other < 0) -to_eye else to_eye) > reach;
    }
    return .{ .gap = widest, .eye_past = eye_past };
}

/// The unit normal of `box`'s sides along axis `i`, also when it is flat
/// along it; null when it is flat along two.
fn acrossSide(box: OrientedBox, i: usize) ?Vec3 {
    const own = box.half_axes[i];
    const normal = if (own.length() > 1e-6) own else box.half_axes[(i + 1) % 3].cross(box.half_axes[(i + 2) % 3]);
    const length = normal.length();
    return if (length > 1e-12) normal.scale(1 / length) else null;
}

test "a pane behind a block is, seen from either side of their plane, also when it reaches nearer" {
    const block: OrientedBox = .ofAabb(.{ .min = .{ .x = -0.2, .y = -0.2, .z = 2 }, .max = .{ .x = 0.2, .y = 0.2, .z = 2.4 } });
    const turned: Mat4 = .fromQuat(.fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, 1.2));
    const pane = placed(.ofAabb(.{ .min = .{ .x = -2, .y = -1, .z = -0.01 }, .max = .{ .x = 2, .y = 1, .z = 0.01 } }), turned.mul(.fromTranslation(.{ .x = 0.9, .y = 0, .z = 2.2 })));
    const eye: Vec3 = .{ .x = -0.3, .y = 0, .z = 0 };
    try std.testing.expectEqual(.second, behind(block, pane, eye).?);
    try std.testing.expectEqual(.first, behind(pane, block, eye).?);
    try std.testing.expectEqual(.first, behind(block, pane, .{ .x = 3, .y = 0, .z = 2 }).?);
}

test "a flat pane parts, and boxes in each other do not" {
    const flat: OrientedBox = .ofAabb(.{ .min = .{ .x = -1, .y = -1, .z = 3 }, .max = .{ .x = 1, .y = 1, .z = 3 } });
    const before: OrientedBox = .ofAabb(.{ .min = .{ .x = -3, .y = -1, .z = 1 }, .max = .{ .x = 3, .y = 1, .z = 3 } });
    try std.testing.expectEqual(.first, behind(flat, before, .zero).?);
    const across: OrientedBox = .ofAabb(.{ .min = .{ .x = 0, .y = -2, .z = 2 }, .max = .{ .x = 0.1, .y = 2, .z = 4 } });
    try std.testing.expectEqual(null, behind(flat, across, .zero));
}
