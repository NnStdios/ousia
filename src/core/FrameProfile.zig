//! Where a client frame's time goes: nanoseconds per `Zone`, averaged over
//! short windows so the numbers stay readable. Off by default, when a
//! `Probe` costs one branch and reads no clock.

const std = @import("std");

/// Plain data; hand out `probe`s and keep it in place while they live.
/// Main thread only.
pub const FrameProfile = @This();

/// How long frames are counted before the averages are refreshed.
const window_ns = std.time.ns_per_s / 2;

/// A measured part of the frame.
pub const Zone = enum {
    input,
    ticks,
    update,
    scene,
    ui_declare,
    ui_overlay,
    clay_layout,
    clay_render,
    draw_fence_wait,
    draw_batch,
    draw_upload,
    draw_prepare_scene,
    draw_acquire,
    draw_record,
    draw_submit,
    draw_present,
    text_measure,
    text_shape,
    gpu_upload,
    gpu_world,
    gpu_mesh,
    gpu_skinned,
    gpu_sprites,
    gpu_quads,
    gpu_blit,

    /// How a zone's time relates to the frame time.
    pub const Kind = enum {
        /// Main-thread time; these zones never overlap.
        cpu,
        /// Main-thread time already counted inside `cpu` zones.
        nested,
        /// Time on the GPU, which runs beside the main thread.
        gpu,
    };

    /// See `Kind`.
    pub fn kind(zone: Zone) Kind {
        return switch (zone) {
            .text_measure, .text_shape => .nested,
            .gpu_upload, .gpu_world, .gpu_mesh, .gpu_skinned, .gpu_sprites, .gpu_quads, .gpu_blit => .gpu,
            else => .cpu,
        };
    }
};

const Totals = std.enums.EnumArray(Zone, u64);

/// Measures zones for a `FrameProfile`; the default measures nothing, so
/// code can hold one without a profile. Copy freely. Main thread only.
pub const Probe = struct {
    profile: ?*FrameProfile = null,

    /// A start time for `stop`.
    pub fn start(handle: Probe) i96 {
        const profile = handle.profile orelse return 0;
        return if (profile.enabled) nowNs() else 0;
    }

    /// Adds the time since `started` to `zone`.
    pub fn stop(handle: Probe, zone: Zone, started: i96) void {
        const profile = handle.profile orelse return;
        if (profile.enabled) profile.add(zone, @intCast(nowNs() - started));
    }

    /// Whether zones are being measured.
    pub fn enabled(handle: Probe) bool {
        const profile = handle.profile orelse return false;
        return profile.enabled;
    }

    /// Adds `ns` measured elsewhere, such as on the GPU, to `zone`.
    pub fn add(handle: Probe, zone: Zone, ns: u64) void {
        const profile = handle.profile orelse return;
        if (profile.enabled) profile.add(zone, ns);
    }
};

enabled: bool = false,
counted: Totals = .initFill(0),
counted_frames: u32 = 0,
counted_ns: u64 = 0,
/// Milliseconds per frame over the last finished window; 0 until one finishes.
zone_ms: std.enums.EnumArray(Zone, f64) = .initFill(0),
frame_ms: f64 = 0,
/// Frame time no `cpu` zone covers.
other_ms: f64 = 0,
/// Raised once per finished window, so a caller can report the new averages.
windows_finished: u64 = 0,

/// A probe into this profile.
pub fn probe(profile: *FrameProfile) Probe {
    return .{ .profile = profile };
}

/// Starts or stops measuring, dropping what was counted. Call between
/// frames: a zone must not be open across a change.
pub fn setEnabled(profile: *FrameProfile, enabled: bool) void {
    if (enabled == profile.enabled) return;
    profile.* = .{ .enabled = enabled, .windows_finished = profile.windows_finished };
}

/// Whether the last finished window saw any GPU time; false on a device
/// without timestamps.
pub fn hasGpuTimes(profile: *const FrameProfile) bool {
    for (std.enums.values(Zone)) |zone| {
        if (zone.kind() == .gpu and profile.zone_ms.get(zone) > 0) return true;
    }
    return false;
}

fn add(profile: *FrameProfile, zone: Zone, ns: u64) void {
    profile.counted.getPtr(zone).* += ns;
}

/// Counts one frame that took `elapsed_ns`, refreshing the averages once a
/// window has passed. Call every frame; does nothing while off.
pub fn finishFrame(profile: *FrameProfile, elapsed_ns: u64) void {
    if (!profile.enabled) return;
    profile.counted_frames += 1;
    profile.counted_ns += elapsed_ns;
    if (profile.counted_ns < window_ns) return;
    const frames: f64 = @floatFromInt(profile.counted_frames);
    profile.frame_ms = msPerFrame(profile.counted_ns, frames);
    var cpu_ms: f64 = 0;
    for (std.enums.values(Zone)) |zone| {
        const ms = msPerFrame(profile.counted.get(zone), frames);
        profile.zone_ms.set(zone, ms);
        if (zone.kind() == .cpu) cpu_ms += ms;
    }
    profile.other_ms = @max(0, profile.frame_ms - cpu_ms);
    profile.counted = .initFill(0);
    profile.counted_frames = 0;
    profile.counted_ns = 0;
    profile.windows_finished += 1;
}

fn msPerFrame(ns: u64, frames: f64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms / frames;
}

fn nowNs() i96 {
    return std.Io.Timestamp.now(std.Options.debug_io, .awake).nanoseconds;
}

const testing = std.testing;

test "a window averages zones per frame and starts counting over" {
    var profile: FrameProfile = .{ .enabled = true };
    const frame_ns = 100 * std.time.ns_per_ms;
    for (0..window_ns / frame_ns) |_| {
        profile.probe().add(.input, 2 * std.time.ns_per_ms);
        profile.finishFrame(frame_ns);
    }
    try testing.expectEqual(1, profile.windows_finished);
    try testing.expectApproxEqAbs(100, profile.frame_ms, 1e-9);
    try testing.expectApproxEqAbs(2, profile.zone_ms.get(.input), 1e-9);
    try testing.expectEqual(0, profile.counted_frames);
    try testing.expectEqual(0, profile.counted.get(.input));
}

test "other time leaves out nested and GPU zones" {
    var profile: FrameProfile = .{ .enabled = true };
    const ms = std.time.ns_per_ms;
    profile.add(.clay_layout, 4 * ms);
    profile.add(.text_measure, 3 * ms);
    profile.add(.gpu_world, 5 * ms);
    profile.finishFrame(window_ns);
    const frame_ms: f64 = window_ns / ms;
    try testing.expectApproxEqAbs(frame_ms - 4, profile.other_ms, 1e-9);
    try testing.expect(profile.hasGpuTimes());
}

test "other time is never negative when zones overrun the frame" {
    var profile: FrameProfile = .{ .enabled = true };
    profile.add(.ticks, window_ns * 2);
    profile.finishFrame(window_ns);
    try testing.expectEqual(0, profile.other_ms);
}

test "while off, probes and frames count nothing" {
    var profile: FrameProfile = .{};
    const probe_off = profile.probe();
    try testing.expectEqual(0, probe_off.start());
    probe_off.add(.input, 5);
    probe_off.stop(.input, 0);
    profile.finishFrame(window_ns);
    try testing.expectEqual(0, profile.counted.get(.input));
    try testing.expectEqual(0, profile.windows_finished);
}

test "a default probe measures nothing" {
    const probe_none: Probe = .{};
    try testing.expect(!probe_none.enabled());
    probe_none.stop(.input, probe_none.start());
}

test "turning the profile on starts from nothing and keeps the window count" {
    var profile: FrameProfile = .{ .enabled = true, .windows_finished = 3 };
    profile.add(.input, 5);
    profile.setEnabled(false);
    profile.setEnabled(true);
    try testing.expectEqual(0, profile.counted.get(.input));
    try testing.expectEqual(3, profile.windows_finished);
}

test "stop measures real elapsed time" {
    var profile: FrameProfile = .{ .enabled = true };
    const zone_probe = profile.probe();
    const started = zone_probe.start();
    zone_probe.stop(.update, started - std.time.ns_per_ms);
    try testing.expect(profile.counted.get(.update) >= std.time.ns_per_ms);
}
