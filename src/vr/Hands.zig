//! Bare hands, as cameras on the headset see them: the pose of every joint.

const std = @import("std");
const core = @import("core");
const xr = @import("openxr.zig");
const Controllers = @import("Controllers.zig");
const Session = @import("Session.zig");

const c = xr.c;
const Pose = core.math.Pose;

/// Free with `deinit`, before its session. Main thread only.
pub const Hands = @This();

/// In the order OpenXR lists them, from the palm out to each finger's tip.
pub const Joint = enum(u5) {
    palm,
    wrist,
    thumb_metacarpal,
    thumb_proximal,
    thumb_distal,
    thumb_tip,
    index_metacarpal,
    index_proximal,
    index_intermediate,
    index_distal,
    index_tip,
    middle_metacarpal,
    middle_proximal,
    middle_intermediate,
    middle_distal,
    middle_tip,
    ring_metacarpal,
    ring_proximal,
    ring_intermediate,
    ring_distal,
    ring_tip,
    little_metacarpal,
    little_proximal,
    little_intermediate,
    little_distal,
    little_tip,
};

pub const joint_count = std.enums.values(Joint).len;

/// The joints of one hand.
pub const State = struct {
    /// In play space, +Z toward the fingertip and +Y out of the back of the hand.
    poses: [joint_count]Pose,
    /// From each joint to the skin, m.
    radii: [joint_count]f32,

    pub fn pose(state: *const State, joint: Joint) Pose {
        return state.poses[@backingInt(joint)];
    }

    /// Whether thumb and index finger touch, which most use as a click.
    pub fn pinches(state: *const State) bool {
        const gap = state.pose(.thumb_tip).position.sub(state.pose(.index_tip).position).length();
        return gap < state.radii[@backingInt(Joint.thumb_tip)] + state.radii[@backingInt(Joint.index_tip)] + pinch_slack;
    }
};

/// How far apart fingertips may be and still count as touching, m.
const pinch_slack = 0.005;

session: *const Session,
trackers: [Controllers.hand_count]c.XrHandTrackerEXT,
/// Left, then right, as of the last `update`; null while a hand cannot be seen.
states: [Controllers.hand_count]?State = @splat(null),

/// Follows both hands, or null where the headset cannot. `session` must stay where it is.
pub fn init(session: *const Session) xr.Error!?Hands {
    const functions = session.headset.hands orelse return null;
    var hands: Hands = .{ .session = session, .trackers = @splat(null) };
    errdefer hands.deinit();
    for (&hands.trackers, [_]c.XrHandEXT{ c.XR_HAND_LEFT_EXT, c.XR_HAND_RIGHT_EXT }) |*tracker, hand| {
        try xr.check(session.headset.instance, "xrCreateHandTrackerEXT", functions.create.?(session.handle, &c.XrHandTrackerCreateInfoEXT{
            .type = c.XR_TYPE_HAND_TRACKER_CREATE_INFO_EXT,
            .hand = hand,
            .handJointSet = c.XR_HAND_JOINT_SET_DEFAULT_EXT,
        }, tracker));
    }
    return hands;
}

/// Stops following them.
pub fn deinit(hands: *Hands) void {
    const functions = hands.session.headset.hands.?;
    for (hands.trackers) |tracker| if (tracker != null) {
        _ = functions.destroy.?(tracker);
    };
}

/// Finds both hands where they will be when `frame` is seen.
pub fn update(hands: *Hands, frame: Session.Frame) xr.Error!void {
    for (hands.trackers, &hands.states) |tracker, *state| state.* = try hands.locate(tracker, frame.time);
}

/// `hand` as of the last `update`; null while it cannot be seen.
pub fn get(hands: *const Hands, hand: Controllers.Hand) ?*const State {
    return if (hands.states[@backingInt(hand)]) |*state| state else null;
}

fn locate(hands: *const Hands, tracker: c.XrHandTrackerEXT, time: i64) xr.Error!?State {
    var joints: [joint_count]c.XrHandJointLocationEXT = undefined;
    var located: c.XrHandJointLocationsEXT = .{
        .type = c.XR_TYPE_HAND_JOINT_LOCATIONS_EXT,
        .jointCount = joint_count,
        .jointLocations = &joints,
    };
    const headset = hands.session.headset;
    try xr.check(headset.instance, "xrLocateHandJointsEXT", headset.hands.?.locate.?(tracker, &c.XrHandJointsLocateInfoEXT{
        .type = c.XR_TYPE_HAND_JOINTS_LOCATE_INFO_EXT,
        .baseSpace = hands.session.space,
        .time = time,
    }, &located));
    if (located.isActive != c.XR_TRUE) return null;
    var state: State = undefined;
    const known = c.XR_SPACE_LOCATION_POSITION_VALID_BIT | c.XR_SPACE_LOCATION_ORIENTATION_VALID_BIT;
    for (joints, &state.poses, &state.radii) |joint, *pose, *radius| {
        if (joint.locationFlags & known != known) return null;
        pose.* = xr.fromPose(joint.pose);
        radius.* = joint.radius;
    }
    return state;
}

test "the joints are OpenXR's" {
    try std.testing.expectEqual(c.XR_HAND_JOINT_COUNT_EXT, joint_count);
    try std.testing.expectEqual(c.XR_HAND_JOINT_INDEX_TIP_EXT, @backingInt(Joint.index_tip));
    try std.testing.expectEqual(c.XR_HAND_JOINT_LITTLE_TIP_EXT, @backingInt(Joint.little_tip));
}
