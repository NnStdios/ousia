//! 2D vector as plain `f32` data (UI, screen space, and 2D game logic).

const std = @import("std");

/// A 2D vector with plain `f32` fields and C layout, for components and
/// serialization.
pub const Vec2 = extern struct {
    x: f32,
    y: f32,

    /// The zero vector.
    pub const zero: Vec2 = .{ .x = 0, .y = 0 };

    /// Component-wise sum.
    pub fn add(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    /// Component-wise difference `a - b`.
    pub fn sub(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }

    /// Uniform scale by `s`.
    pub fn scale(v: Vec2, s: f32) Vec2 {
        return .{ .x = v.x * s, .y = v.y * s };
    }

    /// Negated copy.
    pub fn neg(v: Vec2) Vec2 {
        return .{ .x = -v.x, .y = -v.y };
    }

    /// Dot product.
    pub fn dot(a: Vec2, b: Vec2) f32 {
        return a.x * b.x + a.y * b.y;
    }

    /// Squared length.
    pub fn lengthSq(v: Vec2) f32 {
        return dot(v, v);
    }

    /// Length in world units.
    pub fn length(v: Vec2) f32 {
        return @sqrt(lengthSq(v));
    }

    /// Unit-length copy; a (near-)zero vector comes back as zero instead of NaN.
    pub fn normalized(v: Vec2) Vec2 {
        const min_length: f32 = 1e-8;
        const l = length(v);
        if (l < min_length) return zero;
        return scale(v, 1.0 / l);
    }
};

test "Vec2 normalized scales to unit length" {
    const n = (Vec2{ .x = 3, .y = 4 }).normalized();
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), n.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), n.y, 1e-6);
}

test "Vec2 normalized of zero stays zero" {
    const n = Vec2.zero.normalized();
    try std.testing.expectEqual(@as(f32, 0), n.x);
    try std.testing.expectEqual(@as(f32, 0), n.y);
}
