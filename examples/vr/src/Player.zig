//! Moves the player's play space through the room with the sticks: the left
//! one walks where the head looks, the right one turns in steps, as smooth
//! turning makes many people sick.

const std = @import("std");
const core = @import("core");
const vr = @import("vr");
const AppVr = @import("app_vr").AppVr;

const Pose = core.math.Pose;
const Quat = core.math.Quat;
const Vec3 = core.math.Vec3;

/// Plain data.
pub const Player = @This();

const walk_speed = 2.0;
const turn_step = std.math.pi / 6.0;
/// How far the stick is pushed to turn, and let go to turn again.
const turn_at = 0.7;
const turn_again_at = 0.3;
const stick_dead_zone = 0.15;
const up: Vec3 = .{ .x = 0, .y = 1, .z = 0 };

/// Where play space is in the room.
origin: Pose = .{},
turned: bool = false,

/// Whether the player asked for the UI to be put in front of them again.
pub fn update(player: *Player, app_vr: *const AppVr, frame: vr.Session.Frame, dt: f32) bool {
    const left = app_vr.controllers.get(.left);
    const right = app_vr.controllers.get(.right);
    player.walk(frame.head, left.stick, dt);
    player.turn(frame.head, right.stick[0]);
    return left.pressed.secondary or right.pressed.secondary;
}

fn walk(player: *Player, head: Pose, stick: [2]f32, dt: f32) void {
    if (@abs(stick[0]) < stick_dead_zone and @abs(stick[1]) < stick_dead_zone) return;
    const look = head.rotation.mul(player.origin.rotation);
    const ahead = look.rotate(.{ .x = 0, .y = 0, .z = 1 });
    const flat: Vec3 = .{ .x = ahead.x, .y = 0, .z = ahead.z };
    if (flat.lengthSq() < 1e-4) return;
    const forward = flat.normalized();
    const side: Vec3 = .{ .x = forward.z, .y = 0, .z = -forward.x };
    player.origin.position = player.origin.position.add(forward.scale(stick[1] * walk_speed * dt)).add(side.scale(stick[0] * walk_speed * dt));
}

/// Turns round the head, wherever in play space it is.
fn turn(player: *Player, head: Pose, stick: f32) void {
    if (@abs(stick) < turn_again_at) player.turned = false;
    if (player.turned or @abs(stick) < turn_at) return;
    player.turned = true;
    const pivot = player.origin.apply(head.position);
    const step: Quat = .fromAxisAngle(up, std.math.copysign(@as(f32, turn_step), stick));
    player.origin = .{
        .position = pivot.add(step.rotate(player.origin.position.sub(pivot))),
        .rotation = player.origin.rotation.mul(step).normalized(),
    };
}
