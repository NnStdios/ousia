//! What a piece of blurry glass has left out of the copy of the scene it
//! reads (`GlassChain.Cover`): everything before the planes of its sides that
//! face the eye. Nothing there can be seen through it, but a blur wide enough
//! would take it in, and take its nearness for that of what is behind.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const depth = @import("depth.zig");
const GlassChain = @import("GlassChain.zig");
const Box = @import("MaterialSections.zig").Box;
const Material = @import("../Material.zig");

const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;

/// Rougher than this, glass blurs what is behind it enough to see.
const blurry_roughness = 0.05;
/// How far before a side the eye has to be, m, for all that is before the
/// side to be left out: nearer, less of it is, so nothing jumps as the eye passes the side.
const fade_distance = 0.25;
/// What is this little before a side, m, is not, so rounding shows nowhere.
const slack = 1e-3;

/// How the scene is seen and stored.
pub const Seen = struct {
    view: Mat4,
    view_projection: Mat4,
    /// Of the glass's layer.
    viewport: vk.Viewport,
    /// Of the glass's layer, as `depth.layerRange` has it.
    range: depth.Range,
};

/// Whether glass of `material` blurs what is behind it.
pub fn blurs(material: *const Material) bool {
    if (!material.letsLightThrough()) return false;
    const scatter = material.transmission.?.scatter.value;
    return material.specular_roughness.value > blurry_roughness or @max(scatter[0], scatter[1], scatter[2]) > 0;
}

/// What glass filling `box` has left out; null when it cannot be told.
pub fn of(box: Box, seen: Seen) ?GlassChain.Cover {
    const eye = (seen.view.invert() orelse return null).transformPoint(.zero);
    const from_clip = seen.view_projection.invert() orelse return null;
    const center = vec(box.center);
    var cover: GlassChain.Cover = .{};
    for (0..3) |i| {
        const half = vec(box.axes[i]);
        const reach = half.length();
        // A flat box has no axis across it, but the way across is that of the other two.
        const across = if (reach > 1e-6) half.scale(1 / reach) else vec(box.axes[(i + 1) % 3]).cross(vec(box.axes[(i + 2) % 3])).normalized();
        const along = eye.sub(center).dot(across);
        const before = @abs(along) - reach;
        if (before <= 0) continue;
        const out = if (along > 0) across else across.scale(-1);
        cover.hidden[i] = @min(before / fade_distance, 1);
        cover.fronts[i] = onScreen(.{ out.x, out.y, out.z, -(out.dot(center) + reach + slack) }, from_clip, seen);
    }
    return cover;
}

/// What glass no nearer than `distance` along the view, m, has left out: all
/// that is nearer, so that it is right for several pieces at once.
pub fn nearerThan(distance: f32, seen: Seen) ?GlassChain.Cover {
    if (distance <= 0) return null;
    const from_view = seen.view.invert() orelse return null;
    const from_clip = seen.view_projection.invert() orelse return null;
    const forward = from_view.transformDir(.{ .x = 0, .y = 0, .z = 1 });
    const there = from_view.transformPoint(.{ .x = 0, .y = 0, .z = distance - slack });
    var cover: GlassChain.Cover = .{};
    cover.hidden[0] = @min(distance / fade_distance, 1);
    cover.fronts[0] = onScreen(.{ -forward.x, -forward.y, -forward.z, forward.dot(there) }, from_clip, seen);
    return cover;
}

/// `plane`, which a world point times its first three plus its last is on when
/// 0, for a point as `GlassChain.Cover.fronts` takes it.
fn onScreen(plane: [4]f32, from_clip: Mat4, seen: Seen) [4]f32 {
    const m = from_clip.m;
    var clip: [4]f32 = undefined;
    for (&clip, 0..) |*c, row| {
        c.* = 0;
        for (plane, m[row * 4 ..][0..4]) |p, value| c.* += p * value;
    }
    const v = seen.viewport;
    const scale = seen.range.max - seen.range.min;
    return .{
        clip[0] * 2 / v.width,
        clip[1] * 2 / v.height,
        clip[2] / scale,
        clip[3] - clip[0] * (1 + 2 * v.x / v.width) - clip[1] * (1 + 2 * v.y / v.height) - clip[2] * seen.range.min / scale,
    };
}

fn vec(v: [4]f32) Vec3 {
    return .{ .x = v[0], .y = v[1], .z = v[2] };
}

test "what is before a pane is left out, and what is behind or beside it is not" {
    const view: Mat4 = .lookTo(.{ .x = 1, .y = 2, .z = -4 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 });
    const projection: Mat4 = .perspective(1.2, 16.0 / 9.0, 0.05);
    const view_projection = view.mul(projection);
    const seen: Seen = .{
        .view = view,
        .view_projection = view_projection,
        .viewport = .{ .x = 0, .y = 900, .width = 1600, .height = -900, .min_depth = 0, .max_depth = 1 },
        .range = .{ .min = 0, .max = 0.5 },
    };
    const pane: Box = .of(.{ .min = .{ .x = 0, .y = 0, .z = 0 }, .max = .{ .x = 2, .y = 3, .z = 0.02 } }, .identity);
    const cover = of(pane, seen).?;
    const Case = struct { point: Vec3, before: bool };
    for ([_]Case{
        .{ .point = .{ .x = 0.5, .y = 1, .z = -1 }, .before = true },
        .{ .point = .{ .x = 5, .y = 0, .z = -0.1 }, .before = true },
        .{ .point = .{ .x = 0.5, .y = 1, .z = 0.1 }, .before = false },
        .{ .point = .{ .x = 5, .y = 0, .z = 40 }, .before = false },
    }) |case| {
        const clip = view_projection.transformPoint4(case.point);
        const at: [4]f32 = .{
            seen.viewport.x + (clip[0] / clip[3] * 0.5 + 0.5) * seen.viewport.width,
            seen.viewport.y + (clip[1] / clip[3] * 0.5 + 0.5) * seen.viewport.height,
            seen.range.min + clip[2] / clip[3] * (seen.range.max - seen.range.min),
            1,
        };
        var left: f32 = 1;
        for (cover.fronts, cover.hidden) |front, hidden| {
            var side: f32 = 0;
            for (front, at) |f, a| side += f * a;
            if (side > 0) left *= 1 - hidden;
        }
        try std.testing.expectApproxEqAbs(@as(f32, if (case.before) 0 else 1), left, 1e-5);
    }
}
