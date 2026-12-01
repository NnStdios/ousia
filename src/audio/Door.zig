//! A mover as a sound's path sees it. The world's corners know nothing of
//! movers, so when a path crosses a shut door, what the door lets through is
//! taken from the path here.

const std = @import("std");
const core = @import("core");

const AcousticGeometry = core.AcousticGeometry;
const Vec3 = core.math.Vec3;
const Pose = core.math.Pose;

/// Plain data, moved by whoever owns it.
const Door = @This();

const bands = 3;
/// How far a door's furthest corner moves to stop blocking at all, m: about 30
/// deg on a normal door, so its sound opens up as it starts to swing.
const open_distance = 0.5;

/// The mover in its own space. The gap it closes stays here as it moves away.
solid: AcousticGeometry.Box,
/// How much a sound keeps on passing through it.
transmission: [bands]f32,
/// Where it stands shut.
start: Pose,
/// 1 shut, 0 open or gone.
shut: f32 = 1,

pub fn init(solid: AcousticGeometry.Box, transmission: [bands]f32, start: Pose) Door {
    return .{ .solid = solid, .transmission = transmission, .start = start };
}

/// Moves it, or takes it from the world if `pose` is null.
pub fn move(door: *Door, pose: ?Pose) void {
    const placed = pose orelse {
        door.shut = 0;
        return;
    };
    var moved: f32 = 0;
    for (0..8) |corner| {
        const point: Vec3 = .{
            .x = if (corner & 1 == 0) door.solid.min.x else door.solid.max.x,
            .y = if (corner & 2 == 0) door.solid.min.y else door.solid.max.y,
            .z = if (corner & 4 == 0) door.solid.min.z else door.solid.max.z,
        };
        moved = @max(moved, placed.apply(point).sub(door.start.apply(point)).length());
    }
    door.shut = 1 - @min(moved / open_distance, 1);
}

/// Whether the straight line between two world points passes through the gap it closes.
pub fn crosses(door: Door, from: Vec3, to: Vec3) bool {
    const start = door.start.unapply(from);
    const end = door.start.unapply(to);
    var enter: f32 = 0;
    var leave: f32 = 1;
    const starts = [3]f32{ start.x, start.y, start.z };
    const ends = [3]f32{ end.x, end.y, end.z };
    const lows = [3]f32{ door.solid.min.x, door.solid.min.y, door.solid.min.z };
    const highs = [3]f32{ door.solid.max.x, door.solid.max.y, door.solid.max.z };
    for (starts, ends, lows, highs) |a, b, low, high| {
        const step = b - a;
        if (step == 0) {
            if (a < low or a > high) return false;
            continue;
        }
        const first = (low - a) / step;
        const second = (high - a) / step;
        enter = @max(enter, @min(first, second));
        leave = @min(leave, @max(first, second));
        if (enter > leave) return false;
    }
    return true;
}

/// What is left of each band after passing through it as it stands.
pub fn keeps(door: Door) [bands]f32 {
    var left: [bands]f32 = undefined;
    for (&left, door.transmission) |*band, passed| band.* = passed + (1 - passed) * (1 - door.shut);
    return left;
}
