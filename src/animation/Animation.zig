//! Skeletal animation over a packed model: two looping clips, a blend
//! between them, and the pose and joint matrices they give. Plain data
//! with no clock of its own, so the server can pose hitboxes the same way.

const std = @import("std");
const core = @import("core");
const format = core.model_format;
const Vec3 = core.math.Vec3;
const Quat = core.math.Quat;
const Mat4 = core.math.Mat4;

/// Holds no memory; the model and pose storage belong to the caller.
pub const Animation = @This();

/// One node's local transform.
pub const NodePose = struct {
    translation: Vec3,
    rotation: Quat,
    scale: Vec3,

    /// The node's local matrix: scale, then rotation, then translation.
    pub fn matrix(node: NodePose) Mat4 {
        return Mat4.fromScale(node.scale).mul(.fromQuat(node.rotation)).mul(.fromTranslation(node.translation));
    }
};

/// A clip and how far through it playback is.
pub const Clip = struct {
    /// Index in `Model.animations`; `format.none` holds the rest pose.
    index: u32 = format.none,
    /// Seconds from the clip's start.
    time: f32 = 0,
};

clips: [2]Clip = @splat(.{}),
/// How much of `clips[1]` shows: 0 is only `clips[0]`, 1 only `clips[1]`.
blend: f32 = 0,

/// The index of the clip called `name`, or `format.none` when there is none.
pub fn findClip(model: format.Model, name: []const u8) u32 {
    for (model.animations, 0..) |animation, i| {
        if (std.mem.eql(u8, model.string(animation.name), name)) return @intCast(i);
    }
    return format.none;
}

/// Moves both clips `seconds` forward, wrapping at each clip's end.
pub fn advance(animation: *Animation, model: format.Model, seconds: f32) void {
    for (&animation.clips) |*clip| {
        if (clip.index == format.none) continue;
        const duration = model.animations[clip.index].duration;
        clip.time = if (duration > 0) @mod(clip.time + seconds, duration) else 0;
    }
}

/// Writes the current pose to `out`; `out` and `scratch` hold one entry per
/// model node, and `scratch` comes back undefined.
pub fn pose(animation: Animation, model: format.Model, out: []NodePose, scratch: []NodePose) void {
    samplePose(model, animation.clips[0], out);
    if (animation.blend <= 0) return;
    samplePose(model, animation.clips[1], scratch);
    blendPoses(out, scratch, animation.blend, out);
}

/// Writes `clip`'s pose to `out`, one entry per model node. Nodes the clip
/// does not animate keep their rest transform; times outside the keys hold
/// the nearest key.
pub fn samplePose(model: format.Model, clip: Clip, out: []NodePose) void {
    std.debug.assert(out.len == model.nodes.len);
    for (out, model.nodes) |*node_pose, node| {
        node_pose.* = .{ .translation = node.translation, .rotation = node.rotation, .scale = node.scale };
    }
    if (clip.index == format.none) return;
    const animation = model.animations[clip.index];
    for (model.channels[animation.first_channel..][0..animation.channel_count]) |channel| {
        if (channel.key_count == 0) continue;
        const node_pose = &out[channel.node];
        const value = sampleChannel(model, channel, clip.time);
        switch (channel.path) {
            .translation => node_pose.translation = vec3(value),
            .rotation => node_pose.rotation = quat(value).normalized(),
            .scale => node_pose.scale = vec3(value),
        }
    }
}

/// Writes `weight` (0..1) of the way from `a` to `b` to `out`, which may be
/// either of them.
pub fn blendPoses(a: []const NodePose, b: []const NodePose, weight: f32, out: []NodePose) void {
    for (a, b, out) |from, to, *result| {
        result.* = .{
            .translation = lerpVec3(from.translation, to.translation, weight),
            .rotation = from.rotation.slerp(to.rotation, weight),
            .scale = lerpVec3(from.scale, to.scale, weight),
        };
    }
}

/// Writes one matrix per joint of `skin` to `out`, taking bind-pose model
/// space to `node_pose`'s model space. `node_matrices` holds one entry per
/// model node and comes back as each node's model-space matrix.
pub fn jointMatrices(model: format.Model, skin: format.Skin, node_pose: []const NodePose, node_matrices: []Mat4, out: []Mat4) void {
    std.debug.assert(out.len == skin.joint_count);
    for (model.nodes, node_pose, node_matrices) |node, local, *matrix| {
        matrix.* = if (node.parent == format.none) local.matrix() else local.matrix().mul(node_matrices[node.parent]);
    }
    const joints = model.joints[skin.first_joint..][0..skin.joint_count];
    const inverse_binds = model.inverse_binds[skin.first_joint..][0..skin.joint_count];
    for (joints, inverse_binds, out) |joint, inverse_bind, *matrix| {
        matrix.* = inverse_bind.mul(node_matrices[joint]);
    }
}

/// The pair of keys around a time; `first == second` past either end.
const KeySpan = struct {
    first: u32,
    second: u32,
    /// 0 at `first`, 1 at `second`.
    factor: f32,
    /// Seconds between the keys.
    seconds: f32,
};

fn keySpan(times: []const f32, time: f32) KeySpan {
    const after = std.sort.partitionPoint(f32, times, time, keyIsAtOrBefore);
    if (after == 0) return .{ .first = 0, .second = 0, .factor = 0, .seconds = 0 };
    if (after == times.len) {
        const last: u32 = @intCast(times.len - 1);
        return .{ .first = last, .second = last, .factor = 0, .seconds = 0 };
    }
    const first = times[after - 1];
    const seconds = times[after] - first;
    return .{ .first = @intCast(after - 1), .second = @intCast(after), .factor = (time - first) / seconds, .seconds = seconds };
}

fn keyIsAtOrBefore(time: f32, key: f32) bool {
    return key <= time;
}

/// The channel's value at `time`; a `Vec3` leaves the fourth float unused.
fn sampleChannel(model: format.Model, channel: format.Channel, time: f32) [4]f32 {
    const span = keySpan(model.key_times[channel.first_time..][0..channel.key_count], time);
    const keys: Keys = .{ .channel = channel, .values = model.key_values[channel.first_value..] };
    if (span.first == span.second or channel.interpolation == .step) return keys.value(span.first);
    if (channel.interpolation == .cubic_spline) return keys.hermite(span);
    const from = keys.value(span.first);
    const to = keys.value(span.second);
    if (channel.path == .rotation) {
        const rotation = quat(from).normalized().slerp(quat(to).normalized(), span.factor);
        return .{ rotation.x, rotation.y, rotation.z, rotation.w };
    }
    var result: [4]f32 = undefined;
    for (&result, from, to) |*out, a, b| out.* = std.math.lerp(a, b, span.factor);
    return result;
}

/// A channel's key values, read per key.
const Keys = struct {
    channel: format.Channel,
    values: []const f32,

    /// The value at key `key`, between its tangents when it has them.
    fn value(keys: Keys, key: u32) [4]f32 {
        const middle: u32 = if (keys.channel.interpolation == .cubic_spline) 1 else 0;
        return keys.entry(key, middle);
    }

    /// Part `part` (in-tangent, value, or out-tangent when cubic) of key `key`.
    fn entry(keys: Keys, key: u32, part: u32) [4]f32 {
        const components = keys.channel.path.components();
        const stride = components * keys.channel.interpolation.valuesPerKey();
        var result: [4]f32 = @splat(0);
        @memcpy(result[0..components], keys.values[key * stride + part * components ..][0..components]);
        return result;
    }

    /// glTF's cubic Hermite spline between the two keys of `span`.
    fn hermite(keys: Keys, span: KeySpan) [4]f32 {
        const t = span.factor;
        const t2 = t * t;
        const t3 = t2 * t;
        const from = keys.value(span.first);
        const out_tangent = keys.entry(span.first, 2);
        const in_tangent = keys.entry(span.second, 0);
        const to = keys.value(span.second);
        var result: [4]f32 = undefined;
        for (&result, from, out_tangent, in_tangent, to) |*out, p0, m0, m1, p1| {
            out.* = (2 * t3 - 3 * t2 + 1) * p0 + (t3 - 2 * t2 + t) * span.seconds * m0 + (-2 * t3 + 3 * t2) * p1 + (t3 - t2) * span.seconds * m1;
        }
        return result;
    }
};

fn vec3(value: [4]f32) Vec3 {
    return .{ .x = value[0], .y = value[1], .z = value[2] };
}

fn quat(value: [4]f32) Quat {
    return .{ .x = value[0], .y = value[1], .z = value[2], .w = value[3] };
}

fn lerpVec3(a: Vec3, b: Vec3, t: f32) Vec3 {
    return a.add(b.sub(a).scale(t));
}

const testing = std.testing;

const up: Vec3 = .{ .x = 0, .y = 1, .z = 0 };

fn expectVec3(expected: Vec3, actual: Vec3) !void {
    try testing.expectApproxEqAbs(expected.x, actual.x, 1e-4);
    try testing.expectApproxEqAbs(expected.y, actual.y, 1e-4);
    try testing.expectApproxEqAbs(expected.z, actual.z, 1e-4);
}

/// One node with a one-second translation channel from `values`.
fn translationModel(interpolation: format.Interpolation, values: []const f32) format.Model {
    const statics = struct {
        const nodes = [_]format.Node{.{ .translation = .{ .x = 9, .y = 9, .z = 9 } }};
        const animations = [_]format.Animation{.{ .first_channel = 0, .channel_count = 1, .duration = 2 }};
        const times = [_]f32{ 1, 2 };
        var channels: [1]format.Channel = undefined;
    };
    statics.channels[0] = .{ .node = 0, .path = .translation, .interpolation = interpolation, .key_count = 2, .first_time = 0, .first_value = 0 };
    return .{ .nodes = &statics.nodes, .animations = &statics.animations, .channels = &statics.channels, .key_times = &statics.times, .key_values = values };
}

fn sampledX(model: format.Model, time: f32) f32 {
    var out: [1]NodePose = undefined;
    samplePose(model, .{ .index = 0, .time = time }, &out);
    return out[0].translation.x;
}

test "linear keys interpolate and hold the nearest key outside their range" {
    const model = translationModel(.linear, &.{ 2, 0, 0, 4, 0, 0 });
    try testing.expectEqual(2, sampledX(model, 0.5));
    try testing.expectEqual(2, sampledX(model, 1));
    try testing.expectEqual(3, sampledX(model, 1.5));
    try testing.expectEqual(4, sampledX(model, 2));
    try testing.expectEqual(4, sampledX(model, 7));
}

test "step keys hold until the next key" {
    const model = translationModel(.step, &.{ 2, 0, 0, 4, 0, 0 });
    try testing.expectEqual(2, sampledX(model, 1.99));
    try testing.expectEqual(4, sampledX(model, 2));
}

test "cubic spline keys pass through their values and follow their tangents" {
    // In-tangent, value, out-tangent per key: from 0 to 1 with slope 0 at both ends.
    const flat = translationModel(.cubic_spline, &.{
        9, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 1, 0, 0, 9, 0, 0,
    });
    try testing.expectEqual(0, sampledX(flat, 1));
    try testing.expectEqual(1, sampledX(flat, 2));
    try testing.expectApproxEqAbs(0.5, sampledX(flat, 1.5), 1e-5);
    try testing.expectApproxEqAbs(0.15625, sampledX(flat, 1.25), 1e-5);

    // Slope 1 at both ends makes the same span a straight line.
    const straight = translationModel(.cubic_spline, &.{
        9, 0, 0, 0, 0, 0, 1, 0, 0,
        1, 0, 0, 1, 0, 0, 9, 0, 0,
    });
    try testing.expectApproxEqAbs(0.25, sampledX(straight, 1.25), 1e-5);
}

test "tangents scale with the time between keys" {
    const statics = struct {
        const nodes = [_]format.Node{.{}};
        const animations = [_]format.Animation{.{ .first_channel = 0, .channel_count = 1, .duration = 4 }};
        const channels = [_]format.Channel{.{ .node = 0, .path = .translation, .interpolation = .cubic_spline, .key_count = 2, .first_time = 0, .first_value = 0 }};
        const times = [_]f32{ 0, 4 };
        const values = [_]f32{ 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, 4, 0, 0, 0, 0, 0 };
    };
    const model: format.Model = .{ .nodes = &statics.nodes, .animations = &statics.animations, .channels = &statics.channels, .key_times = &statics.times, .key_values = &statics.values };
    // Slope 1 per second over 4 s from 0 to 4 is a straight line.
    try testing.expectApproxEqAbs(1, sampledX(model, 1), 1e-5);
}

test "rotation keys take the shorter arc even when stored with opposite signs" {
    const quarter = Quat.fromAxisAngle(up, std.math.pi / 2.0);
    const statics = struct {
        const nodes = [_]format.Node{.{}};
        const animations = [_]format.Animation{.{ .first_channel = 0, .channel_count = 1, .duration = 1 }};
        const channels = [_]format.Channel{.{ .node = 0, .path = .rotation, .interpolation = .linear, .key_count = 2, .first_time = 0, .first_value = 0 }};
        const times = [_]f32{ 0, 1 };
        var values: [8]f32 = undefined;
    };
    statics.values = .{ 0, 0, 0, 1, -quarter.x, -quarter.y, -quarter.z, -quarter.w };
    const model: format.Model = .{ .nodes = &statics.nodes, .animations = &statics.animations, .channels = &statics.channels, .key_times = &statics.times, .key_values = &statics.values };
    var out: [1]NodePose = undefined;
    samplePose(model, .{ .index = 0, .time = 0.5 }, &out);
    const expected = Quat.fromAxisAngle(up, std.math.pi / 4.0);
    try testing.expectApproxEqAbs(expected.y, out[0].rotation.y, 1e-5);
    try testing.expectApproxEqAbs(expected.w, out[0].rotation.w, 1e-5);
}

test "nodes without a channel, and a missing clip, keep the rest pose" {
    const model = translationModel(.linear, &.{ 2, 0, 0, 4, 0, 0 });
    var out: [1]NodePose = undefined;
    samplePose(model, .{}, &out);
    try testing.expectEqual(9, out[0].translation.x);
}

test "a channel with no keys leaves its node alone" {
    const statics = struct {
        const nodes = [_]format.Node{.{ .translation = .{ .x = 5, .y = 0, .z = 0 } }};
        const animations = [_]format.Animation{.{ .first_channel = 0, .channel_count = 1, .duration = 1 }};
        const channels = [_]format.Channel{.{ .node = 0, .path = .translation, .interpolation = .linear, .key_count = 0, .first_time = 0, .first_value = 0 }};
    };
    const model: format.Model = .{ .nodes = &statics.nodes, .animations = &statics.animations, .channels = &statics.channels };
    try testing.expectEqual(5, sampledX(model, 0.5));
}

test "advance wraps at the clip's end and leaves a zero-length clip at its start" {
    const statics = struct {
        const animations = [_]format.Animation{
            .{ .first_channel = 0, .channel_count = 0, .duration = 2 },
            .{ .first_channel = 0, .channel_count = 0, .duration = 0 },
        };
    };
    const model: format.Model = .{ .animations = &statics.animations };
    var animation: Animation = .{ .clips = .{ .{ .index = 0, .time = 1.5 }, .{ .index = 1 } } };
    animation.advance(model, 1);
    try testing.expectApproxEqAbs(0.5, animation.clips[0].time, 1e-5);
    try testing.expectEqual(0, animation.clips[1].time);
}

test "blend weights pick either clip at the ends and mix between" {
    const a = [_]NodePose{.{ .translation = .zero, .rotation = .identity, .scale = .{ .x = 1, .y = 1, .z = 1 } }};
    const b = [_]NodePose{.{ .translation = .{ .x = 2, .y = 0, .z = 0 }, .rotation = .fromAxisAngle(up, std.math.pi / 2.0), .scale = .{ .x = 3, .y = 3, .z = 3 } }};
    var out: [1]NodePose = undefined;

    blendPoses(&a, &b, 0, &out);
    try expectVec3(a[0].translation, out[0].translation);
    blendPoses(&a, &b, 1, &out);
    try expectVec3(b[0].scale, out[0].scale);
    try testing.expectApproxEqAbs(b[0].rotation.y, out[0].rotation.y, 1e-5);

    blendPoses(&a, &b, 0.5, &out);
    try expectVec3(.{ .x = 1, .y = 0, .z = 0 }, out[0].translation);
    try expectVec3(.{ .x = 2, .y = 2, .z = 2 }, out[0].scale);
    try testing.expectApproxEqAbs(Quat.fromAxisAngle(up, std.math.pi / 4.0).y, out[0].rotation.y, 1e-5);
}

test "pose shows only the first clip at blend 0, and mixes both above it" {
    const model = translationModel(.linear, &.{ 2, 0, 0, 4, 0, 0 });
    var out: [1]NodePose = undefined;
    var scratch: [1]NodePose = undefined;
    var animation: Animation = .{ .clips = .{ .{ .index = 0, .time = 1 }, .{ .index = 0, .time = 2 } } };
    animation.pose(model, &out, &scratch);
    try testing.expectEqual(2, out[0].translation.x);
    animation.blend = 0.5;
    animation.pose(model, &out, &scratch);
    try testing.expectApproxEqAbs(3, out[0].translation.x, 1e-5);
}

test "joint matrices follow the chain and leave the bind pose unmoved" {
    // Two joints 1 m apart up +Y; the tip's inverse bind undoes its bind position.
    const statics = struct {
        const nodes = [_]format.Node{
            .{},
            .{ .parent = 0, .translation = .{ .x = 0, .y = 1, .z = 0 } },
        };
        const joints = [_]u32{ 0, 1 };
        const inverse_binds = [_]Mat4{ .identity, .fromTranslation(.{ .x = 0, .y = -1, .z = 0 }) };
    };
    const model: format.Model = .{ .nodes = &statics.nodes, .joints = &statics.joints, .inverse_binds = &statics.inverse_binds };
    const skin: format.Skin = .{ .first_joint = 0, .joint_count = 2 };
    var node_pose: [2]NodePose = undefined;
    samplePose(model, .{}, &node_pose);
    var node_matrices: [2]Mat4 = undefined;
    var matrices: [2]Mat4 = undefined;
    const tip_vertex: Vec3 = .{ .x = 0, .y = 2, .z = 0 };

    jointMatrices(model, skin, &node_pose, &node_matrices, &matrices);
    try expectVec3(tip_vertex, matrices[1].transformPoint(tip_vertex));

    // Rotating the root swings the child; in our algebra +Y turns to +Z about +X.
    node_pose[0].rotation = .fromAxisAngle(.{ .x = 1, .y = 0, .z = 0 }, std.math.pi / 2.0);
    jointMatrices(model, skin, &node_pose, &node_matrices, &matrices);
    try expectVec3(node_pose[0].rotation.rotate(tip_vertex), matrices[1].transformPoint(tip_vertex));
}

test "findClip finds a clip by name" {
    const statics = struct {
        const animations = [_]format.Animation{
            .{ .name = .{ .offset = 0, .len = 4 }, .first_channel = 0, .channel_count = 0, .duration = 1 },
            .{ .name = .{ .offset = 4, .len = 3 }, .first_channel = 0, .channel_count = 0, .duration = 1 },
        };
    };
    const model: format.Model = .{ .strings = "idlerun", .animations = &statics.animations };
    try testing.expectEqual(1, findClip(model, "run"));
    try testing.expectEqual(format.none, findClip(model, "jump"));
}
