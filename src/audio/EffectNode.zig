//! A voice's effects, as a node of its own in miniaudio's graph. A voice with
//! no effects has none of these, and pays nothing.

const std = @import("std");
const zaudio = @import("zaudio");
const VoiceEffect = @import("VoiceEffect.zig");

/// Heap-allocated so the node can point back at it. Free with `destroy` once
/// nothing feeds it. The effects' contexts must outlive it.
const EffectNode = @This();

/// More than any voice needs today; only used slots cost anything.
pub const effects_max = 4;

const channels = 2;

gpa: std.mem.Allocator,
node: *zaudio.Node,
effects: [effects_max]VoiceEffect,
effect_count: usize,

/// Output bus that carries what effects send on, for a node that has one.
pub const send_bus = 1;

const vtable: zaudio.Node.VTable = .{
    .onProcess = onProcess,
    .onGetRequiredInputFrameCount = null,
    .input_bus_count = 1,
    .output_bus_count = 1,
    // An effect's tail, such as an HRTF's last few ms, outlasts the voice's input.
    .flags = .{ .continuous_processing = true },
};

const vtable_with_send: zaudio.Node.VTable = .{
    .onProcess = onProcessWithSend,
    .onGetRequiredInputFrameCount = null,
    .input_bus_count = 1,
    .output_bus_count = 2,
    .flags = .{ .continuous_processing = true },
};

extern fn ousiaOwnedNodeCreate(graph: *zaudio.NodeGraph, config: *const zaudio.Node.Config, owner: *anyopaque, out: *?*zaudio.Node) zaudio.Result;
extern fn ousiaOwnedNodeDestroy(node: *zaudio.Node) void;
extern fn ousiaOwnedNodeOwner(node: *zaudio.Node) *anyopaque;

/// Adds a node to `graph` running `effects` in order, unconnected. With `send`,
/// it also has `send_bus` to attach; miniaudio sees to it that whatever reads
/// that bus gets the same block, with no delay.
pub fn create(gpa: std.mem.Allocator, graph: *zaudio.NodeGraph, effects: []const VoiceEffect, send: bool) (std.mem.Allocator.Error || zaudio.Error)!*EffectNode {
    std.debug.assert(effects.len <= effects_max);
    const effect_node = try gpa.create(EffectNode);
    errdefer gpa.destroy(effect_node);
    var config: zaudio.Node.Config = .init();
    config.vtable = @constCast(if (send) &vtable_with_send else &vtable);
    const node_channels = [_]u32{ channels, channels };
    config.input_channels = &node_channels;
    config.output_channels = &node_channels;
    var node: ?*zaudio.Node = null;
    try zaudio.maybeError(ousiaOwnedNodeCreate(graph, &config, effect_node, &node));
    effect_node.* = .{ .gpa = gpa, .node = node.?, .effects = undefined, .effect_count = effects.len };
    @memcpy(effect_node.effects[0..effects.len], effects);
    return effect_node;
}

pub fn destroy(effect_node: *EffectNode) void {
    ousiaOwnedNodeDestroy(effect_node.node);
    effect_node.gpa.destroy(effect_node);
}

fn onProcess(node: *zaudio.Node, frames_in: ?*[*]const f32, _: ?*u32, frames_out: *[*]f32, frame_count_out: *u32) callconv(.c) void {
    const out = frames_out.*[0 .. frame_count_out.* * channels];
    runEffects(node, frames_in, out, out[0..0]);
}

fn onProcessWithSend(node: *zaudio.Node, frames_in: ?*[*]const f32, _: ?*u32, frames_out: *[*]f32, frame_count_out: *u32) callconv(.c) void {
    const buses: [*]const [*]f32 = @ptrCast(frames_out);
    const out = buses[0][0 .. frame_count_out.* * channels];
    const send = buses[send_bus][0..out.len];
    @memset(send, 0);
    runEffects(node, frames_in, out, send);
}

fn runEffects(node: *zaudio.Node, frames_in: ?*[*]const f32, out: []f32, send: []f32) void {
    const effect_node: *EffectNode = @ptrCast(@alignCast(ousiaOwnedNodeOwner(node)));
    std.mem.copyForwards(f32, out, frames_in.?.*[0..out.len]); // input is never null without allow_null_input
    for (effect_node.effects[0..effect_node.effect_count]) |effect| effect.process(effect.ctx, out, send);
}
