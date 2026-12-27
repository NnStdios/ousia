//! The two hand controllers: where they are, and every button, trigger, and
//! stick, the same for all brands. What they do is the game's.

const std = @import("std");
const core = @import("core");
const xr = @import("openxr.zig");
const Session = @import("Session.zig");

const c = xr.c;
const Pose = core.math.Pose;
const Vec3 = core.math.Vec3;

/// Free with `deinit`, after its session. Main thread only.
pub const Controllers = @This();

pub const hand_count = 2;

pub const Hand = enum(u1) { left, right };

/// What is held down. `primary` is A or X, `secondary` B or Y.
pub const Buttons = packed struct(u8) {
    trigger: bool = false,
    squeeze: bool = false,
    stick: bool = false,
    primary: bool = false,
    secondary: bool = false,
    menu: bool = false,
    _: u2 = 0,

    /// Those held now that were not `before`.
    pub fn pressedSince(now: Buttons, before: Buttons) Buttons {
        return @bitCast(@as(u8, @bitCast(now)) & ~@as(u8, @bitCast(before)));
    }
};

/// One controller now, all at rest while it is off or put down.
pub const State = struct {
    connected: bool = false,
    /// Where it points, along +Z, in play space; null while it cannot be seen.
    aim: ?Pose = null,
    /// Where a fist round it is: +Z along the barrel of what it holds, tilted
    /// to `aim` as the controller is shaped. Null while it cannot be seen.
    grip: ?Pose = null,
    /// How `grip` moves, m/s, and turns, radians/s about each axis.
    velocity: Vec3 = .zero,
    spin: Vec3 = .zero,
    /// How far each is pressed, 0 to 1.
    trigger: f32 = 0,
    squeeze: f32 = 0,
    /// -1 to 1, +X right and +Y away from the player.
    stick: [2]f32 = .{ 0, 0 },
    buttons: Buttons = .{},
    /// Those that went down since the last frame.
    pressed: Buttons = .{},
};

/// Pressed past `press_at` a trigger counts as a button held, until it is let go past `release_at`.
const press_at = 0.6;
const release_at = 0.4;

const Kind = enum { aim, grip, trigger, squeeze, stick, stick_click, primary, secondary, menu, vibration };
const kind_count = std.enums.values(Kind).len;

session: *const Session,
set: c.XrActionSet,
actions: [kind_count]c.XrAction,
hands: [hand_count]c.XrPath,
aim_spaces: [hand_count]c.XrSpace,
grip_spaces: [hand_count]c.XrSpace,
/// Left, then right; as of the last `update`.
states: [hand_count]State = @splat(.{}),

/// Listens to the controllers of `session`, which must stay where it is.
pub fn init(session: *const Session) xr.Error!Controllers {
    const instance = session.headset.instance;
    var controllers: Controllers = .{
        .session = session,
        .set = null,
        .actions = @splat(null),
        .hands = .{ try path(instance, "/user/hand/left"), try path(instance, "/user/hand/right") },
        .aim_spaces = @splat(null),
        .grip_spaces = @splat(null),
    };
    var set_info: c.XrActionSetCreateInfo = .{ .type = c.XR_TYPE_ACTION_SET_CREATE_INFO };
    xr.setName(&set_info.actionSetName, "controllers");
    xr.setName(&set_info.localizedActionSetName, "Controllers");
    try xr.check(instance, "xrCreateActionSet", c.xrCreateActionSet(instance, &set_info, &controllers.set));
    // The actions go with their set, and the spaces with the session.
    errdefer _ = c.xrDestroyActionSet(controllers.set);
    for (&controllers.actions, std.enums.values(Kind)) |*action, kind| action.* = try controllers.createAction(kind);

    for (profiles) |profile| try controllers.suggest(profile);
    try xr.check(instance, "xrAttachSessionActionSets", c.xrAttachSessionActionSets(session.handle, &c.XrSessionActionSetsAttachInfo{
        .type = c.XR_TYPE_SESSION_ACTION_SETS_ATTACH_INFO,
        .countActionSets = 1,
        .actionSets = &controllers.set,
    }));
    for (controllers.hands, &controllers.aim_spaces, &controllers.grip_spaces) |hand, *aim, *grip| {
        aim.* = try controllers.createSpace(.aim, hand);
        grip.* = try controllers.createSpace(.grip, hand);
    }
    return controllers;
}

/// Stops listening.
pub fn deinit(controllers: *Controllers) void {
    _ = c.xrDestroyActionSet(controllers.set);
}

/// Reads both controllers, placed where they will be when `frame` is seen.
pub fn update(controllers: *Controllers, frame: Session.Frame) xr.Error!void {
    const session = controllers.session;
    const active: c.XrActiveActionSet = .{ .actionSet = controllers.set, .subactionPath = c.XR_NULL_PATH };
    const synced = c.xrSyncActions(session.handle, &c.XrActionsSyncInfo{ .type = c.XR_TYPE_ACTIONS_SYNC_INFO, .countActiveActionSets = 1, .activeActionSets = &active });
    try xr.check(session.headset.instance, "xrSyncActions", synced);
    for (std.enums.values(Hand)) |hand| {
        const state = &controllers.states[@backingInt(hand)];
        // Without focus every action is at rest, so what was held is let go.
        state.* = if (synced == c.XR_SESSION_NOT_FOCUSED) .{} else try controllers.read(hand, state.buttons, frame.time);
    }
}

/// The state of `hand` as of the last `update`.
pub fn get(controllers: *const Controllers, hand: Hand) *const State {
    return &controllers.states[@backingInt(hand)];
}

/// Shakes the controller in `hand`, `strength` 0 to 1, for as short as it can with 0 `seconds`.
pub fn vibrate(controllers: *const Controllers, hand: Hand, strength: f32, seconds: f32) void {
    const vibration: c.XrHapticVibration = .{
        .type = c.XR_TYPE_HAPTIC_VIBRATION,
        .duration = if (seconds <= 0) c.XR_MIN_HAPTIC_DURATION else @intFromFloat(seconds * std.time.ns_per_s),
        .frequency = c.XR_FREQUENCY_UNSPECIFIED,
        .amplitude = std.math.clamp(strength, 0, 1),
    };
    // Only decoration, so a controller that cannot is no failure.
    _ = c.xrApplyHapticFeedback(controllers.session.handle, &c.XrHapticActionInfo{
        .type = c.XR_TYPE_HAPTIC_ACTION_INFO,
        .action = controllers.actions[@backingInt(Kind.vibration)],
        .subactionPath = controllers.hands[@backingInt(hand)],
    }, @ptrCast(&vibration));
}

/// Where each brand has what, below `/user/hand/<side>/`. The runtime maps the
/// rest onto the nearest of these.
const Profile = struct {
    name: [:0]const u8,
    /// The same on both hands.
    both: []const Binding = &.{},
    left: []const Binding = &.{},
    right: []const Binding = &.{},
};

const Binding = struct { Kind, []const u8 };

const poses = [_]Binding{ .{ .aim, "input/aim/pose" }, .{ .grip, "input/grip/pose" }, .{ .vibration, "output/haptic" } };

const profiles = [_]Profile{
    // Quest 2 and 3, Rift S; also what WiVRn calls most others.
    .{
        .name = "/interaction_profiles/oculus/touch_controller",
        .both = &(poses ++ [_]Binding{ .{ .trigger, "input/trigger/value" }, .{ .squeeze, "input/squeeze/value" }, .{ .stick, "input/thumbstick" }, .{ .stick_click, "input/thumbstick/click" } }),
        .left = &.{ .{ .primary, "input/x/click" }, .{ .secondary, "input/y/click" }, .{ .menu, "input/menu/click" } },
        .right = &.{ .{ .primary, "input/a/click" }, .{ .secondary, "input/b/click" } },
    },
    .{
        .name = "/interaction_profiles/valve/index_controller",
        .both = &(poses ++ [_]Binding{ .{ .trigger, "input/trigger/value" }, .{ .squeeze, "input/squeeze/value" }, .{ .stick, "input/thumbstick" }, .{ .stick_click, "input/thumbstick/click" }, .{ .primary, "input/a/click" }, .{ .secondary, "input/b/click" } }),
    },
    // One button and a menu, which every runtime has.
    .{
        .name = "/interaction_profiles/khr/simple_controller",
        .both = &(poses ++ [_]Binding{ .{ .trigger, "input/select/click" }, .{ .menu, "input/menu/click" } }),
    },
};

/// More than any profile binds on both hands.
const bindings_max = 32;

fn suggest(controllers: *const Controllers, profile: Profile) xr.Error!void {
    const instance = controllers.session.headset.instance;
    var bindings: [bindings_max]c.XrActionSuggestedBinding = undefined;
    var count: u32 = 0;
    for ([_][]const u8{ "left", "right" }, [_][]const Binding{ profile.left, profile.right }) |side, own| {
        for ([_][]const Binding{ profile.both, own }) |list| for (list) |binding| {
            var buffer: [c.XR_MAX_PATH_LENGTH]u8 = undefined;
            const text = std.mem.printSentinel(&buffer, "/user/hand/{s}/{s}", .{ side, binding[1] }, 0) catch unreachable; // all are short
            bindings[count] = .{ .action = controllers.actions[@backingInt(binding[0])], .binding = try path(instance, text) };
            count += 1;
        };
    }
    // A runtime may not know a brand; the others still work.
    xr.check(instance, profile.name, c.xrSuggestInteractionProfileBindings(instance, &c.XrInteractionProfileSuggestedBinding{
        .type = c.XR_TYPE_INTERACTION_PROFILE_SUGGESTED_BINDING,
        .interactionProfile = try path(instance, profile.name),
        .countSuggestedBindings = count,
        .suggestedBindings = &bindings,
    })) catch {};
}

fn createAction(controllers: *const Controllers, kind: Kind) xr.Error!c.XrAction {
    var info: c.XrActionCreateInfo = .{
        .type = c.XR_TYPE_ACTION_CREATE_INFO,
        .actionType = switch (kind) {
            .aim, .grip => c.XR_ACTION_TYPE_POSE_INPUT,
            .trigger, .squeeze => c.XR_ACTION_TYPE_FLOAT_INPUT,
            .stick => c.XR_ACTION_TYPE_VECTOR2F_INPUT,
            .stick_click, .primary, .secondary, .menu => c.XR_ACTION_TYPE_BOOLEAN_INPUT,
            .vibration => c.XR_ACTION_TYPE_VIBRATION_OUTPUT,
        },
        .countSubactionPaths = hand_count,
        .subactionPaths = &controllers.hands,
    };
    xr.setName(&info.actionName, @tagName(kind));
    xr.setName(&info.localizedActionName, switch (kind) {
        .aim => "Pointing",
        .grip => "Holding",
        .trigger => "Trigger",
        .squeeze => "Squeeze",
        .stick => "Stick",
        .stick_click => "Stick click",
        .primary => "A or X",
        .secondary => "B or Y",
        .menu => "Menu",
        .vibration => "Vibration",
    });
    var action: c.XrAction = null;
    try xr.check(controllers.session.headset.instance, "xrCreateAction", c.xrCreateAction(controllers.set, &info, &action));
    return action;
}

fn createSpace(controllers: *const Controllers, kind: Kind, hand: c.XrPath) xr.Error!c.XrSpace {
    var space: c.XrSpace = null;
    try xr.check(controllers.session.headset.instance, "xrCreateActionSpace", c.xrCreateActionSpace(controllers.session.handle, &c.XrActionSpaceCreateInfo{
        .type = c.XR_TYPE_ACTION_SPACE_CREATE_INFO,
        .action = controllers.actions[@backingInt(kind)],
        .subactionPath = hand,
        .poseInActionSpace = xr.toPose(.{}),
    }, &space));
    return space;
}

fn read(controllers: *const Controllers, hand: Hand, before: Buttons, time: i64) xr.Error!State {
    const index = @backingInt(hand);
    var state: State = .{};
    var is_active: c.XrActionStatePose = .{ .type = c.XR_TYPE_ACTION_STATE_POSE };
    const instance = controllers.session.headset.instance;
    try xr.check(instance, "xrGetActionStatePose", c.xrGetActionStatePose(controllers.session.handle, &controllers.ask(.grip, hand), &is_active));
    state.connected = is_active.isActive == c.XR_TRUE;
    if (!state.connected) return state;

    if (try controllers.locate(controllers.aim_spaces[index], time)) |found| state.aim = found.pose;
    if (try controllers.locate(controllers.grip_spaces[index], time)) |found| {
        state.grip = found.pose;
        state.velocity = found.velocity;
        state.spin = found.spin;
    }
    state.trigger = try controllers.readFloat(.trigger, hand);
    state.squeeze = try controllers.readFloat(.squeeze, hand);
    var stick: c.XrActionStateVector2f = .{ .type = c.XR_TYPE_ACTION_STATE_VECTOR2F };
    try xr.check(instance, "xrGetActionStateVector2f", c.xrGetActionStateVector2f(controllers.session.handle, &controllers.ask(.stick, hand), &stick));
    if (stick.isActive == c.XR_TRUE) state.stick = .{ stick.currentState.x, stick.currentState.y };
    state.buttons = .{
        .trigger = isHeld(before.trigger, state.trigger),
        .squeeze = isHeld(before.squeeze, state.squeeze),
        .stick = try controllers.readButton(.stick_click, hand),
        .primary = try controllers.readButton(.primary, hand),
        .secondary = try controllers.readButton(.secondary, hand),
        .menu = try controllers.readButton(.menu, hand),
    };
    state.pressed = state.buttons.pressedSince(before);
    return state;
}

const Located = struct { pose: Pose, velocity: Vec3, spin: Vec3 };

fn locate(controllers: *const Controllers, space: c.XrSpace, time: i64) xr.Error!?Located {
    var velocity: c.XrSpaceVelocity = .{ .type = c.XR_TYPE_SPACE_VELOCITY };
    var location: c.XrSpaceLocation = .{ .type = c.XR_TYPE_SPACE_LOCATION, .next = &velocity };
    try xr.check(controllers.session.headset.instance, "xrLocateSpace", c.xrLocateSpace(space, controllers.session.space, time, &location));
    const known = c.XR_SPACE_LOCATION_POSITION_VALID_BIT | c.XR_SPACE_LOCATION_ORIENTATION_VALID_BIT;
    if (location.locationFlags & known != known) return null;
    const moves = velocity.velocityFlags & c.XR_SPACE_VELOCITY_LINEAR_VALID_BIT != 0;
    const spins = velocity.velocityFlags & c.XR_SPACE_VELOCITY_ANGULAR_VALID_BIT != 0;
    const spin = velocity.angularVelocity;
    return .{
        .pose = xr.fromPose(location.pose),
        .velocity = if (moves) xr.fromVector(velocity.linearVelocity) else .zero,
        // An axis of rotation, so mirrored like a rotation's rather than a position.
        .spin = if (spins) .{ .x = -spin.x, .y = -spin.y, .z = spin.z } else .zero,
    };
}

fn ask(controllers: *const Controllers, kind: Kind, hand: Hand) c.XrActionStateGetInfo {
    return .{
        .type = c.XR_TYPE_ACTION_STATE_GET_INFO,
        .action = controllers.actions[@backingInt(kind)],
        .subactionPath = controllers.hands[@backingInt(hand)],
    };
}

fn readFloat(controllers: *const Controllers, kind: Kind, hand: Hand) xr.Error!f32 {
    var state: c.XrActionStateFloat = .{ .type = c.XR_TYPE_ACTION_STATE_FLOAT };
    try xr.check(controllers.session.headset.instance, "xrGetActionStateFloat", c.xrGetActionStateFloat(controllers.session.handle, &controllers.ask(kind, hand), &state));
    return if (state.isActive == c.XR_TRUE) state.currentState else 0;
}

fn readButton(controllers: *const Controllers, kind: Kind, hand: Hand) xr.Error!bool {
    var state: c.XrActionStateBoolean = .{ .type = c.XR_TYPE_ACTION_STATE_BOOLEAN };
    try xr.check(controllers.session.headset.instance, "xrGetActionStateBoolean", c.xrGetActionStateBoolean(controllers.session.handle, &controllers.ask(kind, hand), &state));
    return state.isActive == c.XR_TRUE and state.currentState == c.XR_TRUE;
}

/// Whether a trigger pressed `value` far counts as held, given whether it did `before`.
fn isHeld(before: bool, value: f32) bool {
    return value > (if (before) @as(f32, release_at) else press_at);
}

fn path(instance: c.XrInstance, text: [:0]const u8) xr.Error!c.XrPath {
    var found: c.XrPath = c.XR_NULL_PATH;
    try xr.check(instance, text, c.xrStringToPath(instance, text.ptr, &found));
    return found;
}

const testing = std.testing;

test "a trigger resting between its two thresholds stays as it was" {
    try testing.expect(!isHeld(false, 0.5));
    try testing.expect(isHeld(false, 0.7));
    try testing.expect(isHeld(true, 0.5));
    try testing.expect(!isHeld(true, 0.3));
}

test "only buttons that went down count as pressed" {
    const before: Buttons = .{ .trigger = true, .menu = true };
    const now: Buttons = .{ .trigger = true, .primary = true };
    try testing.expectEqual(Buttons{ .primary = true }, now.pressedSince(before));
}

test "no profile binds more than there is room for" {
    for (profiles) |profile| try testing.expect(2 * profile.both.len + profile.left.len + profile.right.len <= bindings_max);
}
