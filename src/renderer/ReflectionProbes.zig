//! A map's reflection probes: a cubemap for each, captured a few a frame
//! (`ReflectionCapture`) until all are, and the probes a draw list reflects.
//! Captures draw only baked light and the world, so they are taken once,
//! as the map loads, and again only when asked.

const std = @import("std");
const core = @import("core");
const DrawList = @import("DrawList.zig");
const Frame = @import("Frame.zig");
const ReflectionCapture = @import("ReflectionCapture.zig");
const Renderer = @import("Renderer.zig");

const log = core.log;
const Vec3 = core.math.Vec3;

/// Owns the cubemaps and arrays; free with `deinit`. Main thread only.
pub const ReflectionProbes = @This();

/// Frame passes and targets left to the game's own drawing in a frame that captures.
const frame_reserve = 32;

/// Where a probe is; see `DrawList.ReflectionProbe`.
pub const Placement = struct {
    position: Vec3,
    box_min: Vec3,
    box_max: Vec3,
    blend_distance: f32,
    /// The baked light at `position`.
    ambient: DrawList.AmbientCube,
};

gpa: std.mem.Allocator,
capture: ReflectionCapture,
/// Every probe, its cubemap created; the first `captured` are drawn.
probes: std.ArrayList(DrawList.ReflectionProbe) = .empty,
captured: usize = 0,
/// How many of `probes` are being captured in the frame being drawn.
capturing: usize = 0,

/// Probes captured at `size` pixels a face; see `ReflectionCapture.init`.
pub fn init(gpa: std.mem.Allocator, gfx: *Renderer, size: u32) Renderer.TextureError!ReflectionProbes {
    return .{ .gpa = gpa, .capture = try .init(gfx, size) };
}

/// Frees every cubemap.
pub fn deinit(probes: *ReflectionProbes, gfx: *Renderer) void {
    probes.clear(gfx);
    probes.probes.deinit(probes.gpa);
    probes.capture.deinit(gfx);
}

/// Replaces the probes with `placements`, none captured yet.
pub fn set(probes: *ReflectionProbes, gfx: *Renderer, placements: []const Placement) (Renderer.TextureError || std.mem.Allocator.Error)!void {
    probes.clear(gfx);
    try probes.probes.ensureTotalCapacity(probes.gpa, placements.len);
    for (placements) |placement| {
        probes.probes.appendAssumeCapacity(.{
            .cubemap = try probes.capture.createCubemap(gfx),
            .position = placement.position,
            .box_min = placement.box_min,
            .box_max = placement.box_max,
            .blend_distance = placement.blend_distance,
            .ambient = placement.ambient,
        });
    }
}

/// Captures every probe again, from the next `captureNext`.
pub fn recapture(probes: *ReflectionProbes) void {
    probes.captured = 0;
    probes.capturing = 0;
}

/// Whether some probes are not captured yet.
pub fn isCapturing(probes: *const ReflectionProbes) bool {
    return probes.captured < probes.probes.items.len;
}

/// Adds passes to `frame` capturing the next probes from `list`'s world,
/// as many as fit beside the game's own passes. Those captured in the
/// previous frame are drawn from now on.
pub fn captureNext(probes: *ReflectionProbes, frame: *Frame, gfx: *const Renderer, list: *const DrawList) Frame.Error!void {
    probes.captured += probes.capturing;
    probes.capturing = 0;
    const per_frame = @min(
        (Frame.passes_max - frame_reserve) / probes.capture.passCount(),
        (Frame.targets_max - frame_reserve) / probes.capture.targetCount(),
    );
    const count = @min(per_frame, probes.probes.items.len - probes.captured);
    for (probes.probes.items[probes.captured..][0..count]) |probe| {
        try probes.capture.record(frame, gfx, list, probe.position, probe.cubemap);
    }
    probes.capturing = count;
    if (probes.captured + count == probes.probes.items.len and count > 0) {
        log.debug(.render, "reflection probes: the last {d} of {d} are being captured", .{ count, probes.probes.items.len });
    }
}

/// The captured probes, for `DrawList.reflection_probes`; valid until the
/// next `set`, `recapture`, or `deinit`.
pub fn drawn(probes: *const ReflectionProbes) []const DrawList.ReflectionProbe {
    return probes.probes.items[0..probes.captured];
}

fn clear(probes: *ReflectionProbes, gfx: *Renderer) void {
    for (probes.probes.items) |probe| gfx.destroyTexture(probe.cubemap);
    probes.probes.clearRetainingCapacity();
    probes.recapture();
}

comptime {
    std.debug.assert(frame_reserve < Frame.passes_max and frame_reserve < Frame.targets_max);
}
