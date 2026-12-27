//! What every use of OpenXR's C API needs: its results as errors, its
//! extensions' functions, and its frame turned into ours.

const std = @import("std");
const core = @import("core");
/// The C API, translated from the pinned headers.
pub const c = @import("openxr_c");

const Pose = core.math.Pose;
const Quat = core.math.Quat;
const Vec3 = core.math.Vec3;

/// A call the headset's software refused; the reason is logged.
pub const Error = error{OpenXrFailed};

/// `result` as an error, logged as `what` having failed.
pub fn check(instance: c.XrInstance, what: []const u8, result: c.XrResult) Error!void {
    if (succeeded(result)) return;
    var buffer: [c.XR_MAX_RESULT_STRING_SIZE]u8 = undefined;
    core.log.err(.vr, "{s} failed: {s}", .{ what, resultName(instance, result, &buffer) });
    return error.OpenXrFailed;
}

/// Whether `result` is no failure; some successes say more than that.
pub fn succeeded(result: c.XrResult) bool {
    return result >= 0;
}

/// What OpenXR calls `result`, or its number where it cannot say.
pub fn resultName(instance: c.XrInstance, result: c.XrResult, buffer: *[c.XR_MAX_RESULT_STRING_SIZE]u8) []const u8 {
    if (instance != null and succeeded(c.xrResultToString(instance, result, buffer))) return std.mem.sliceTo(buffer, 0);
    return std.fmt.bufPrint(buffer, "result {d}", .{result}) catch unreachable; // any number fits
}

/// The function `name` of an extension `instance` was made with, never null. `Function` is its `PFN_` type.
pub fn function(comptime Function: type, instance: c.XrInstance, name: [:0]const u8) Error!Function {
    var found: c.PFN_xrVoidFunction = null;
    try check(instance, name, c.xrGetInstanceProcAddr(instance, name.ptr, &found));
    return @ptrCast(found);
}

/// `text` in a fixed-size C string field, cut off when too long.
pub fn setName(field: []u8, text: []const u8) void {
    const len = @min(text.len, field.len - 1);
    @memset(field, 0);
    @memcpy(field[0..len], text[0..len]);
}

// OpenXR is right-handed with -Z forward, the engine left-handed with +Z
// forward: one is the other in a mirror, which turns rotations about X and Y
// round and leaves those about Z.

/// A position or velocity in metres, from or to OpenXR's frame.
pub fn fromVector(v: c.XrVector3f) Vec3 {
    return .{ .x = v.x, .y = v.y, .z = -v.z };
}

/// The other way round.
pub fn toVector(v: Vec3) c.XrVector3f {
    return .{ .x = v.x, .y = v.y, .z = -v.z };
}

/// Where something is and how it is turned, from OpenXR's frame.
pub fn fromPose(pose: c.XrPosef) Pose {
    const q = pose.orientation;
    return .{ .position = fromVector(pose.position), .rotation = .{ .x = -q.x, .y = -q.y, .z = q.z, .w = q.w } };
}

/// The other way round.
pub fn toPose(pose: Pose) c.XrPosef {
    const q = pose.rotation;
    return .{ .position = toVector(pose.position), .orientation = .{ .x = -q.x, .y = -q.y, .z = q.z, .w = q.w } };
}

const testing = std.testing;

test "a head turned right in OpenXR's frame looks right in ours" {
    // A right-handed turn about +Y goes left, so to the right it is negative.
    const angle = -std.math.pi / 6.0;
    const pose = fromPose(.{
        .position = .{ .x = 1, .y = 1.7, .z = -2 },
        .orientation = .{ .x = 0, .y = @sin(angle / 2.0), .z = 0, .w = @cos(angle / 2.0) },
    });
    try testing.expectEqual(Vec3{ .x = 1, .y = 1.7, .z = 2 }, pose.position);
    const ahead = pose.rotation.rotate(.{ .x = 0, .y = 0, .z = 1 });
    try testing.expectApproxEqAbs(@as(f32, 0.5), ahead.x, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), ahead.y, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.8660254), ahead.z, 1e-5);
}

test "a head looking up in OpenXR's frame looks up in ours" {
    const angle = std.math.pi / 6.0;
    const pose = fromPose(.{
        .position = .{ .x = 0, .y = 0, .z = 0 },
        .orientation = .{ .x = @sin(angle / 2.0), .y = 0, .z = 0, .w = @cos(angle / 2.0) },
    });
    const ahead = pose.rotation.rotate(.{ .x = 0, .y = 0, .z = 1 });
    try testing.expectApproxEqAbs(@as(f32, 0.5), ahead.y, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.8660254), ahead.z, 1e-5);
}

test "turning any point is the same in both frames" {
    const turn: c.XrQuaternionf = blk: {
        const q = Quat.fromAxisAngle(.{ .x = 0.3, .y = -1, .z = 0.7 }, 1.1);
        break :blk .{ .x = q.x, .y = q.y, .z = q.z, .w = q.w };
    };
    const theirs: Quat = .{ .x = turn.x, .y = turn.y, .z = turn.z, .w = turn.w };
    const point: Vec3 = .{ .x = 0.4, .y = 2, .z = -1.5 };
    const turned = theirs.rotate(point);
    const ours = fromPose(.{ .orientation = turn, .position = .{ .x = 0, .y = 0, .z = 0 } }).rotation.rotate(.{ .x = point.x, .y = point.y, .z = -point.z });
    try testing.expectApproxEqAbs(turned.x, ours.x, 1e-5);
    try testing.expectApproxEqAbs(turned.y, ours.y, 1e-5);
    try testing.expectApproxEqAbs(-turned.z, ours.z, 1e-5);
}

test "poses come back as they were" {
    const pose: Pose = .{ .position = .{ .x = 1, .y = 2, .z = 3 }, .rotation = .fromAxisAngle(.{ .x = 1, .y = 2, .z = -1 }, 0.8) };
    try testing.expectEqual(pose, fromPose(toPose(pose)));
}
