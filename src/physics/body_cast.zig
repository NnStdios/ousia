//! `b3Body_CastShape` and `b3Body_OverlapShape` called so that their
//! arguments reach Box3D intact. Internal to `physics`.
//!
//! Zig 0.17.0's LLVM backend (every release mode) drops the `byval` of the
//! by-memory struct arguments of this call on x86_64 System V: the query
//! filter and body transform reach Box3D as garbage, so casts miss. The
//! 12-byte vectors before them, split over two registers, shift the
//! attributes off their arguments (see `UPSTREAM.md`). Declaring each vector
//! as the two registers it is passed in leaves nothing to split.
//! Windows and AArch64 lower the call correctly and use the binding.

const builtin = @import("builtin");
const b3 = @import("box3d");

const affected = builtin.cpu.arch == .x86_64 and builtin.os.tag != .windows;

/// `body.castShape`, with the same arguments and result.
pub fn castShape(
    body: b3.Body,
    origin: b3.Pos,
    proxy: *const b3.ShapeProxy,
    translation: b3.Vec3,
    filter: b3.QueryFilter,
    max_fraction: f32,
    can_encroach: bool,
    body_transform: b3.WorldTransform,
) b3.BodyCastResult {
    if (!affected) return body.castShape(origin, proxy, translation, filter, max_fraction, can_encroach, body_transform);
    if (b3.double_precision) @compileError("the System V cast workaround assumes single-precision positions");
    const cast = @extern(*const fn (
        body: b3.Body,
        origin_xy: @Vector(2, f32),
        origin_z: f32,
        proxy: *const b3.ShapeProxy,
        translation_xy: @Vector(2, f32),
        translation_z: f32,
        filter: b3.QueryFilter,
        max_fraction: f32,
        can_encroach: bool,
        body_transform: b3.WorldTransform,
    ) callconv(.c) b3.BodyCastResult, .{ .name = "b3Body_CastShape" });
    return cast(
        body,
        .{ origin.x, origin.y },
        origin.z,
        proxy,
        .{ translation.x, translation.y },
        translation.z,
        filter,
        max_fraction,
        can_encroach,
        body_transform,
    );
}

/// `body.overlapShape`, with the same arguments and result.
pub fn overlapShape(body: b3.Body, origin: b3.Pos, proxy: *const b3.ShapeProxy, filter: b3.QueryFilter, body_transform: b3.WorldTransform) bool {
    if (!affected) return body.overlapShape(origin, proxy, filter, body_transform);
    if (b3.double_precision) @compileError("the System V cast workaround assumes single-precision positions");
    const overlap = @extern(*const fn (
        body: b3.Body,
        origin_xy: @Vector(2, f32),
        origin_z: f32,
        proxy: *const b3.ShapeProxy,
        filter: b3.QueryFilter,
        body_transform: b3.WorldTransform,
    ) callconv(.c) bool, .{ .name = "b3Body_OverlapShape" });
    return overlap(body, .{ origin.x, origin.y }, origin.z, proxy, filter, body_transform);
}
