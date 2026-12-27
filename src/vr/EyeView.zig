//! How to draw what one eye sees. A lens shows more to one side than to the
//! other, while the renderer's cameras see as far to each: so an eye's camera
//! is turned to the middle of what its lens shows, where being even wastes
//! little. The headset is told where the camera looked and puts the picture
//! right, which is exact, as the camera stays where the eye is.

const std = @import("std");
const core = @import("core");

const Pose = core.math.Pose;
const Quat = core.math.Quat;
const Vec3 = core.math.Vec3;

/// Plain data.
pub const EyeView = @This();

/// How far a lens shows, as angles from straight ahead in radians: `left` and
/// `down` are negative.
pub const Fov = struct {
    left: f32,
    right: f32,
    up: f32,
    down: f32,
};

/// Pixels across and down.
pub const Size = struct { width: u32, height: u32 };

/// Where the eye is, turned to the middle of what its lens shows.
pub const Camera = struct {
    pose: Pose,
    /// Half of what it sees across and up, as tangents.
    tan_half_width: f32,
    tan_half_height: f32,

    /// The full vertical field of view in radians, as `DrawList.Camera` takes it.
    pub fn fovY(camera: Camera) f32 {
        return 2 * std.math.atan(camera.tan_half_height);
    }
};

pose: Pose,
/// The least it has to see across and up to fill the lens, as tangents of half of it.
tan_half_width: f32,
tan_half_height: f32,

/// The view of an eye at `eye`, looking straight ahead, through a lens showing `fov`.
pub fn init(eye: Pose, fov: Fov) EyeView {
    const turn = turnTo((fov.left + fov.right) / 2, (fov.up + fov.down) / 2);
    const back = turn.conjugate();
    var view: EyeView = .{ .pose = .{ .position = eye.position, .rotation = turn.mul(eye.rotation).normalized() }, .tan_half_width = 0, .tan_half_height = 0 };
    // Straight edges stay straight from any side, so the corners reach farthest.
    for ([_]f32{ fov.left, fov.right }) |across| for ([_]f32{ fov.up, fov.down }) |up| {
        const corner = back.rotate(.{ .x = @tan(across), .y = @tan(up), .z = 1 });
        view.tan_half_width = @max(view.tan_half_width, @abs(corner.x / corner.z));
        view.tan_half_height = @max(view.tan_half_height, @abs(corner.y / corner.z));
    };
    return view;
}

/// The camera to draw a picture of `size` with, which sees a little more where its shape is not the view's.
pub fn cameraFor(view: EyeView, size: Size) Camera {
    const aspect = @as(f32, @floatFromInt(size.width)) / @as(f32, @floatFromInt(size.height));
    const tan_half_height = @max(view.tan_half_height, view.tan_half_width / aspect);
    return .{ .pose = view.pose, .tan_half_width = tan_half_height * aspect, .tan_half_height = tan_half_height };
}

/// The size of picture as sharp as one of `wanted` pixels showing exactly `fov`, at most `max`.
pub fn pictureSize(view: EyeView, fov: Fov, wanted: Size, max: Size) Size {
    return .{
        .width = pixels(wanted.width, 2 * view.tan_half_width / (@tan(fov.right) - @tan(fov.left)), max.width),
        .height = pixels(wanted.height, 2 * view.tan_half_height / (@tan(fov.up) - @tan(fov.down)), max.height),
    };
}

/// Even, as video encoders like it.
fn pixels(wanted: u32, times: f32, max: u32) u32 {
    const scaled: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(wanted)) * times / 2));
    return @min(@max(scaled, 1) * 2, max);
}

/// Turns straight ahead `right` and then `up`, in radians.
fn turnTo(right: f32, up: f32) Quat {
    const pitch: Quat = .fromAxisAngle(.{ .x = 1, .y = 0, .z = 0 }, -up);
    return pitch.mul(.fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, right));
}

const testing = std.testing;

/// About what a Quest 2 reports for its left eye.
const test_fov: Fov = .{ .left = -0.907, .right = 0.733, .up = 0.768, .down = -0.873 };

test "a lens showing as much to every side is looked through straight" {
    const eye: Pose = .{ .position = .{ .x = 1, .y = 2, .z = 3 }, .rotation = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, 0.4) };
    const view: EyeView = .init(eye, .{ .left = -0.7, .right = 0.7, .up = 0.6, .down = -0.6 });
    try testing.expectApproxEqAbs(@tan(@as(f32, 0.7)), view.tan_half_width, 1e-5);
    try testing.expectApproxEqAbs(@tan(@as(f32, 0.6)), view.tan_half_height, 1e-5);
    try testing.expectApproxEqAbs(eye.rotation.y, view.pose.rotation.y, 1e-6);
    try testing.expectEqual(eye.position, view.pose.position);
}

test "the camera sees everything the lens shows" {
    const eye: Pose = .{ .rotation = .fromAxisAngle(.{ .x = 0.2, .y = 1, .z = 0.1 }, 0.9) };
    const seen = EyeView.init(eye, test_fov).cameraFor(.{ .width = 1800, .height = 2000 });
    const steps = 8;
    for (0..steps + 1) |i| for (0..steps + 1) |j| {
        const across = std.math.lerp(@tan(test_fov.left), @tan(test_fov.right), @as(f32, @floatFromInt(i)) / steps);
        const up = std.math.lerp(@tan(test_fov.down), @tan(test_fov.up), @as(f32, @floatFromInt(j)) / steps);
        const world = eye.rotation.rotate(.{ .x = across, .y = up, .z = 1 });
        const local = seen.pose.rotation.conjugate().rotate(world);
        try testing.expect(local.z > 0);
        try testing.expect(@abs(local.x / local.z) <= seen.tan_half_width * 1.0001);
        try testing.expect(@abs(local.y / local.z) <= seen.tan_half_height * 1.0001);
    };
}

test "an eye that sees farther to the left looks to the left, and wastes little" {
    const view: EyeView = .init(.{}, test_fov);
    const ahead = view.pose.rotation.rotate(.{ .x = 0, .y = 0, .z = 1 });
    try testing.expect(ahead.x < 0 and ahead.y < 0);
    const wanted: Size = .{ .width = 1000, .height = 1000 };
    const size = view.pictureSize(test_fov, wanted, .{ .width = 4096, .height = 4096 });
    const share = @as(f32, @floatFromInt(size.width * size.height)) / @as(f32, @floatFromInt(wanted.width * wanted.height));
    try testing.expect(share >= 1 and share < 1.15);
    // Without turning, both sides as far as the farther one.
    const straight = @tan(-test_fov.left) * 2 / (@tan(test_fov.right) - @tan(test_fov.left)) * @tan(-test_fov.down) * 2 / (@tan(test_fov.up) - @tan(test_fov.down));
    try testing.expect(share < straight);
}

test "the picture is no larger than the headset takes, and its camera then has its shape" {
    const view: EyeView = .init(.{}, test_fov);
    const size = view.pictureSize(test_fov, .{ .width = 5000, .height = 2000 }, .{ .width = 3000, .height = 4096 });
    try testing.expectEqual(@as(u32, 3000), size.width);
    const seen = view.cameraFor(size);
    try testing.expectApproxEqAbs(@as(f32, 3000) / @as(f32, @floatFromInt(size.height)), seen.tan_half_width / seen.tan_half_height, 1e-4);
    try testing.expect(seen.tan_half_width >= view.tan_half_width and seen.tan_half_height >= view.tan_half_height);
}
