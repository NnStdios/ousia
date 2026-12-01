//! One mix bus: its chain of effects, as a node in miniaudio's graph.

const std = @import("std");
const zaudio = @import("zaudio");
const Compressor = @import("Compressor.zig");
const Ducker = @import("Ducker.zig");
const Limiter = @import("Limiter.zig");

/// Heap-allocated so the node can point back at it. `process` runs on the
/// audio thread; the setters may be called from any thread.
const BusNode = @This();

/// Which effects a bus runs, in the order listed. Null skips one.
pub const Chain = struct {
    compressor: ?Compressor = null,
    ducker: ?Ducker = null,
    limiter: ?Limiter = null,
    /// Buses this one makes way for.
    keys: [2]?*const BusNode = @splat(null),
};

const channels = 2;

gpa: std.mem.Allocator,
node: *zaudio.Node,
chain: Chain,
/// Peak of the last block, before ducking; written and read on the audio thread.
level: f32 = 0,
ducking_depth: std.atomic.Value(f32) = .init(0),
limiter_ceiling: std.atomic.Value(f32) = .init(1),
/// Off, the limiter is skipped along with its delay.
limiter_enabled: std.atomic.Value(bool) = .init(true),

const vtable: zaudio.Node.VTable = .{
    .onProcess = onProcess,
    .onGetRequiredInputFrameCount = null,
    .input_bus_count = 1,
    .output_bus_count = 1,
    // The limiter's delayed tail and any release still need blocks with no input.
    .flags = .{ .continuous_processing = true },
};

extern fn ousiaOwnedNodeCreate(graph: *zaudio.NodeGraph, config: *const zaudio.Node.Config, owner: *anyopaque, out: *?*zaudio.Node) zaudio.Result;
extern fn ousiaOwnedNodeDestroy(node: *zaudio.Node) void;
extern fn ousiaOwnedNodeOwner(node: *zaudio.Node) *anyopaque;

/// Adds a bus to `graph`, unconnected. Free with `destroy`, before the graph.
pub fn create(gpa: std.mem.Allocator, graph: *zaudio.NodeGraph, chain: Chain) (std.mem.Allocator.Error || zaudio.Error)!*BusNode {
    const bus = try gpa.create(BusNode);
    errdefer gpa.destroy(bus);
    var config: zaudio.Node.Config = .init();
    config.vtable = @constCast(&vtable);
    const bus_channels = [_]u32{channels};
    config.input_channels = &bus_channels;
    config.output_channels = &bus_channels;
    var node: ?*zaudio.Node = null;
    try zaudio.maybeError(ousiaOwnedNodeCreate(graph, &config, bus, &node));
    bus.* = .{ .gpa = gpa, .node = node.?, .chain = chain };
    return bus;
}

pub fn destroy(bus: *BusNode) void {
    ousiaOwnedNodeDestroy(bus.node);
    bus.gpa.destroy(bus);
}

fn onProcess(node: *zaudio.Node, frames_in: ?*[*]const f32, _: ?*u32, frames_out: *[*]f32, frame_count_out: *u32) callconv(.c) void {
    const bus: *BusNode = @ptrCast(@alignCast(ousiaOwnedNodeOwner(node)));
    const out = frames_out.*[0 .. frame_count_out.* * channels];
    std.mem.copyForwards(f32, out, frames_in.?.*[0..out.len]); // input is never null without allow_null_input
    bus.process(out);
}

/// Runs the chain over interleaved stereo `frames` in place.
pub fn process(bus: *BusNode, frames: []f32) void {
    if (bus.chain.compressor) |*compressor| compressor.process(frames);
    bus.level = peak(frames);
    if (bus.chain.ducker) |*ducker| ducker.process(frames, bus.keyLevel(), bus.ducking_depth.load(.monotonic));
    if (bus.chain.limiter) |*limiter| {
        if (bus.limiter_enabled.load(.monotonic)) {
            limiter.process(frames, bus.limiter_ceiling.load(.monotonic));
        } else {
            limiter.reset();
        }
    }
}

/// How loud the buses this one makes way for were last block. A bus can run
/// before its keys, so this may lag a block, far under any ducking attack.
fn keyLevel(bus: BusNode) f32 {
    var level: f32 = 0;
    for (bus.chain.keys) |key| {
        if (key) |source| level = @max(level, source.level);
    }
    return level;
}

fn peak(frames: []const f32) f32 {
    var loudest: f32 = 0;
    for (frames) |sample| loudest = @max(loudest, @abs(sample));
    return loudest;
}

const testing = std.testing;

fn headless(chain: Chain) BusNode {
    return .{ .gpa = testing.allocator, .node = undefined, .chain = chain };
}

test "a bus ducks by its key, and ignores keys that are quiet" {
    var key = headless(.{});
    var bus = headless(.{ .ducker = .init(.{ .attack_ms = 0.5 }, 48000), .keys = .{ &key, null } });
    bus.ducking_depth.store(0.5, .monotonic);

    var frames: [960]f32 = @splat(0.5);
    bus.process(&frames);
    try testing.expectEqual(0.5, frames[frames.len - 1]);

    key.level = 1;
    bus.process(&frames);
    try testing.expectApproxEqAbs(0.25, frames[frames.len - 1], 1e-3);
}

test "a bus reports its level before ducking, so two buses cannot duck each other to silence" {
    var key = headless(.{});
    key.level = 1;
    var bus = headless(.{ .ducker = .init(.{}, 48000), .keys = .{ &key, null } });
    bus.ducking_depth.store(1, .monotonic);
    var frames: [960]f32 = @splat(0.5);
    bus.process(&frames);
    try testing.expectEqual(0.5, bus.level);
}

test "a bus with its limiter off passes sound through with no delay" {
    var bus = headless(.{ .limiter = .init(.{}, 48000) });
    bus.limiter_enabled.store(false, .monotonic);
    var frames: [8]f32 = .{ 1.5, -1.5, 0, 0, 0, 0, 0, 0 };
    bus.process(&frames);
    try testing.expectEqual(1.5, frames[0]);
    try testing.expectEqual(-1.5, frames[1]);
}

test "a bus runs its limiter last, at the ceiling it was given" {
    var bus = headless(.{ .limiter = .init(.{}, 48000) });
    bus.limiter_ceiling.store(0.5, .monotonic);
    var frames: [960]f32 = @splat(1);
    bus.process(&frames);
    for (frames) |sample| try testing.expect(sample <= 0.5);
    try testing.expectApproxEqAbs(0.5, frames[frames.len - 1], 1e-3);
}
