//! Angle conversions and canonical-range wrapping.

const std = @import("std");

/// tau / 360.
pub const radians_per_degree: f32 = std.math.tau / 360.0;

/// Degrees to radians.
pub fn toRadians(degrees: f32) f32 {
    return degrees * radians_per_degree;
}

/// Radians to degrees.
pub fn toDegrees(radians: f32) f32 {
    return radians / radians_per_degree;
}

/// Wraps into `[-pi, pi)`; both `+pi` and `-pi` come out as `-pi`.
pub fn wrapRadians(a: f32) f32 {
    const tau: f32 = std.math.tau;
    const half: f32 = std.math.pi;
    const wrapped = @mod(a, tau);
    return if (wrapped >= half) wrapped - tau else wrapped;
}

/// Wraps into `[-180, 180)`; both `+180` and `-180` come out as `-180`.
pub fn wrapDegrees(a: f32) f32 {
    const wrapped = @mod(a, 360.0);
    return if (wrapped >= 180.0) wrapped - 360.0 else wrapped;
}

/// Shortest signed rotation from `from` to `to`, in `[-pi, pi)`.
pub fn deltaRadians(from: f32, to: f32) f32 {
    return wrapRadians(to - from);
}

/// Shortest signed rotation from `from` to `to`, in `[-180, 180)`.
pub fn deltaDegrees(from: f32, to: f32) f32 {
    return wrapDegrees(to - from);
}

test "angles wrapRadians maps onto [-pi, pi)" {
    const pi: f32 = std.math.pi;
    try std.testing.expectApproxEqAbs(@as(f32, 0), wrapRadians(0), 1e-6);
    try std.testing.expectApproxEqAbs(-pi, wrapRadians(pi), 1e-6);
    try std.testing.expectApproxEqAbs(-pi, wrapRadians(-pi), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), wrapRadians(2 * pi), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), wrapRadians(-2 * pi), 1e-6);
    try std.testing.expectApproxEqAbs(-pi / 2, wrapRadians(3 * pi / 2), 1e-6);
    try std.testing.expectApproxEqAbs(pi / 2, wrapRadians(-3 * pi / 2), 1e-6);
}

test "angles wrapDegrees maps onto [-180, 180)" {
    try std.testing.expectApproxEqAbs(@as(f32, 0), wrapDegrees(0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -180), wrapDegrees(180), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -180), wrapDegrees(-180), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), wrapDegrees(720), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -90), wrapDegrees(270), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 90), wrapDegrees(-270), 1e-6);
}

test "angles delta takes the shortest way" {
    try std.testing.expectApproxEqAbs(@as(f32, 20), deltaDegrees(350, 10), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -20), deltaDegrees(10, 350), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), deltaDegrees(180, -180), 1e-6);
}

test "angles degree and radian conversions round trip" {
    try std.testing.expectApproxEqAbs(@as(f32, 90), toDegrees(toRadians(90)), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), toRadians(toDegrees(0.5)), 1e-6);
}
