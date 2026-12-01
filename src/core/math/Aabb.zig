//! Axis-aligned bounding box as plain `f32` data.

const std = @import("std");
const Vec3 = @import("Vec3.zig").Vec3;

/// Axis-aligned box between `min` and `max`, both inclusive.
pub const Aabb = extern struct {
    min: Vec3,
    max: Vec3,

    /// Box of `half` size per axis around `center`.
    pub fn fromCenterHalf(center: Vec3, half: Vec3) Aabb {
        return .{ .min = center.sub(half), .max = center.add(half) };
    }

    /// Whether `p` is inside or on the surface.
    pub fn contains(b: Aabb, p: Vec3) bool {
        return p.x >= b.min.x and p.x <= b.max.x and
            p.y >= b.min.y and p.y <= b.max.y and
            p.z >= b.min.z and p.z <= b.max.z;
    }

    /// Smallest box covering both.
    pub fn merged(b: Aabb, other: Aabb) Aabb {
        return .{
            .min = .{
                .x = @min(b.min.x, other.min.x),
                .y = @min(b.min.y, other.min.y),
                .z = @min(b.min.z, other.min.z),
            },
            .max = .{
                .x = @max(b.max.x, other.max.x),
                .y = @max(b.max.y, other.max.y),
                .z = @max(b.max.z, other.max.z),
            },
        };
    }
};

test "Aabb contains is inclusive at the corners" {
    const b = Aabb.fromCenterHalf(.{ .x = 1, .y = 1, .z = 1 }, .{ .x = 1, .y = 1, .z = 1 });
    try std.testing.expect(b.contains(.{ .x = 0, .y = 0, .z = 0 }));
    try std.testing.expect(b.contains(.{ .x = 2, .y = 2, .z = 2 }));
    try std.testing.expect(!b.contains(.{ .x = 2.1, .y = 1, .z = 1 }));
}

test "Aabb merged covers both" {
    const a = Aabb.fromCenterHalf(Vec3.zero, .{ .x = 1, .y = 1, .z = 1 });
    const b = Aabb.fromCenterHalf(.{ .x = 5, .y = 0, .z = 0 }, .{ .x = 1, .y = 1, .z = 1 });
    const m = a.merged(b);
    try std.testing.expect(m.contains(.{ .x = -1, .y = -1, .z = -1 }));
    try std.testing.expect(m.contains(.{ .x = 6, .y = 1, .z = 1 }));
    try std.testing.expect(!m.contains(.{ .x = 2.5, .y = 2.5, .z = 0 }));
}
