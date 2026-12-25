//! A map's reflection probes: a cubemap for each, captured a few a frame
//! (`ReflectionCapture`) until all are, and the probes a draw list reflects.
//! Captures draw only the world, its baked light, and the sky, so they are
//! taken as the map loads, and again only when asked: `relight` when the
//! sky changes. Each bounce after the first captures every probe again,
//! seeing the last bounce's reflections, so shiny surfaces show each other.
//! Captures after the first set go into a second set of cubemaps, so the
//! last finished set is drawn until the next one is done.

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

/// Most bounces `setBounces` takes; each one past the first adds a capture
/// of every probe as the map loads.
pub const bounces_max = 8;

/// Where a probe is; see `DrawList.ReflectionProbe`.
pub const Placement = struct {
    position: Vec3,
    box_min: Vec3,
    box_max: Vec3,
    blend_distance: f32,
    /// The baked light at `position`.
    ambient: DrawList.AmbientCube,
    /// How the light at `position` answers the sky.
    sky: DrawList.SkyCube = @splat(.{}),
};

gpa: std.mem.Allocator,
capture: ReflectionCapture,
/// Every probe twice, alike but for their cubemaps; the second set is
/// empty until a second bounce is captured.
sets: [2]std.ArrayList(DrawList.ReflectionProbe) = .{ .empty, .empty },
/// The set being captured into, whose first `captured` probes are done.
target: u1 = 0,
captured: usize = 0,
/// How many of the target's probes are being captured in the frame being drawn.
capturing: usize = 0,
/// Bounces finished since captures last started over; the last one is in
/// the set that is not `target`.
bounces_done: u32 = 0,
/// Whether a set was ever finished, so it is drawn while another is captured.
finished_one: bool = false,
/// Set by `relight` while capturing, to capture again once done.
relight_pending: bool = false,
/// Bounces to capture; see `setBounces`.
bounces: u32 = 1,
/// What bounces after the first draw: the game's world, reflecting the last bounce.
bounce_list: DrawList,

/// Probes captured at `size` pixels a face; see `ReflectionCapture.init`.
pub fn init(gpa: std.mem.Allocator, gfx: *Renderer, size: u32) Renderer.TextureError!ReflectionProbes {
    return .{ .gpa = gpa, .capture = try .init(gfx, size), .bounce_list = .init(gpa) };
}

/// Frees every cubemap.
pub fn deinit(probes: *ReflectionProbes, gfx: *Renderer) void {
    for (&probes.sets) |*set_probes| {
        destroyCubemaps(gfx, set_probes.items);
        set_probes.deinit(probes.gpa);
    }
    probes.bounce_list.deinit();
    probes.capture.deinit(gfx);
}

/// Replaces the probes with `placements`, none captured yet.
pub fn set(probes: *ReflectionProbes, gfx: *Renderer, placements: []const Placement) (Renderer.TextureError || std.mem.Allocator.Error)!void {
    for (&probes.sets) |*set_probes| {
        destroyCubemaps(gfx, set_probes.items);
        set_probes.clearRetainingCapacity();
    }
    probes.recapture();
    const first = &probes.sets[0];
    try first.ensureTotalCapacity(probes.gpa, placements.len);
    for (placements) |placement| {
        first.appendAssumeCapacity(.{
            .cubemap = try probes.capture.createCubemap(gfx),
            .position = placement.position,
            .box_min = placement.box_min,
            .box_max = placement.box_max,
            .blend_distance = placement.blend_distance,
            .ambient = placement.ambient,
            .sky = placement.sky,
        });
    }
}

/// Captures every probe again, as `recapture`, at `size` pixels a face from now on.
pub fn setSize(probes: *ReflectionProbes, gfx: *Renderer, size: u32) Renderer.TextureError!void {
    if (size != probes.capture.size) {
        const capture: ReflectionCapture = try .init(gfx, size);
        probes.capture.deinit(gfx);
        probes.capture = capture;
        destroyCubemaps(gfx, probes.sets[1].items);
        probes.sets[1].clearRetainingCapacity();
        for (probes.sets[0].items) |*probe| {
            const cubemap = try probes.capture.createCubemap(gfx);
            gfx.destroyTexture(probe.cubemap);
            probe.cubemap = cubemap;
        }
    }
    probes.recapture();
}

/// Captures every probe again, from the next `captureNext`, drawing none
/// until each is captured; for a new map.
pub fn recapture(probes: *ReflectionProbes) void {
    probes.target = 0;
    probes.captured = 0;
    probes.capturing = 0;
    probes.bounces_done = 0;
    probes.finished_one = false;
    probes.relight_pending = false;
}

/// Captures every probe again, as `recapture`, while the last finished set
/// is drawn, for when the light changed (a new sky). Called while captures
/// are under way, it starts over once they are done, so a sky changing every
/// frame is followed a full capture behind.
pub fn relight(probes: *ReflectionProbes) void {
    if (!probes.finished_one) return probes.recapture();
    if (probes.isCapturing()) {
        probes.relight_pending = true;
        return;
    }
    probes.startOver();
}

/// Starts the bounces over into the set not drawn.
fn startOver(probes: *ReflectionProbes) void {
    probes.captured = 0;
    probes.capturing = 0;
    probes.bounces_done = 0;
    probes.relight_pending = false;
}

/// Captures `count` bounces, from 1 to `bounces_max`: at 1, shiny surfaces
/// show each other without their reflections. More bounces are captured
/// on from the last; fewer capture every probe again. Over 1 keeps a
/// second cubemap for each probe.
pub fn setBounces(probes: *ReflectionProbes, gfx: *Renderer, count: u32) void {
    std.debug.assert(count >= 1 and count <= bounces_max);
    if (count == probes.bounces) return;
    probes.bounces = count;
    if (count < probes.bounces_done) {
        probes.relight();
    } else if (count == probes.bounces_done) {
        probes.captured = 0;
        probes.capturing = 0;
    }
    if (count == 1 and !probes.finished_one) {
        destroyCubemaps(gfx, probes.sets[1].items);
        probes.sets[1].clearRetainingCapacity();
    }
}

/// Whether some bounces are not captured yet.
pub fn isCapturing(probes: *const ReflectionProbes) bool {
    return probes.bounces_done < probes.bounces;
}

/// Adds passes to `frame` capturing the next probes from `list`'s world,
/// as many as fit beside the game's own passes. Those captured in the
/// previous frame are drawn from now on, or once their bounce is finished.
pub fn captureNext(probes: *ReflectionProbes, frame: *Frame, gfx: *Renderer, list: *const DrawList) (Frame.Error || Renderer.TextureError || std.mem.Allocator.Error)!void {
    probes.captured += probes.capturing;
    probes.capturing = 0;
    const probe_count = probes.sets[0].items.len;
    if (probes.captured == probe_count) probes.finishBounce();
    if (!probes.isCapturing()) return;

    var light: Frame.SceneLight = .baked;
    var from = list;
    if (probes.target == 1) try probes.makeSecondSet(gfx);
    if (probes.bounces_done > 0) {
        probes.bounce_list.world = list.world;
        probes.bounce_list.clear_color = list.clear_color;
        probes.bounce_list.time_seconds = list.time_seconds;
        probes.bounce_list.reflection_probes = probes.sets[probes.target ^ 1].items;
        light = .baked_and_reflections;
        from = &probes.bounce_list;
    }
    const per_frame = @min(
        (Frame.passes_max - frame_reserve) / probes.capture.passCount(),
        (Frame.targets_max - frame_reserve) / probes.capture.targetCount(),
    );
    const count = @min(per_frame, probe_count - probes.captured);
    for (probes.sets[probes.target].items[probes.captured..][0..count]) |probe| {
        try probes.capture.record(frame, gfx, from, light, probe.position, probe.cubemap);
    }
    probes.capturing = count;
}

fn finishBounce(probes: *ReflectionProbes) void {
    probes.bounces_done += 1;
    probes.captured = 0;
    probes.target ^= 1;
    probes.finished_one = true;
    if (!probes.isCapturing() and probes.relight_pending) probes.startOver();
    if (probes.sets[0].items.len > 0) {
        log.debug(.render, "reflection probes: bounce {d} of {d} captured", .{ probes.bounces_done, probes.bounces });
    }
}

/// Gives the second set its probes, each with a cubemap of its own, unless it has them.
fn makeSecondSet(probes: *ReflectionProbes, gfx: *Renderer) (Renderer.TextureError || std.mem.Allocator.Error)!void {
    const second = &probes.sets[1];
    if (second.items.len == probes.sets[0].items.len) return;
    try second.ensureTotalCapacity(probes.gpa, probes.sets[0].items.len);
    for (probes.sets[0].items) |probe| {
        var copy = probe;
        copy.cubemap = try probes.capture.createCubemap(gfx);
        second.appendAssumeCapacity(copy);
    }
}

/// The probes to draw, for `DrawList.reflection_probes`: those of the first
/// bounce captured so far, then the last finished bounce's. Valid until the
/// next `set`, `setSize`, `recapture`, `setBounces`, `captureNext`, or `deinit`.
pub fn drawn(probes: *const ReflectionProbes) []const DrawList.ReflectionProbe {
    if (!probes.finished_one) return probes.sets[0].items[0..probes.captured];
    return probes.sets[probes.target ^ 1].items;
}

fn destroyCubemaps(gfx: *Renderer, probes: []const DrawList.ReflectionProbe) void {
    for (probes) |probe| gfx.destroyTexture(probe.cubemap);
}

comptime {
    std.debug.assert(frame_reserve < Frame.passes_max and frame_reserve < Frame.targets_max);
}
