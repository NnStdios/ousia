//! Turns one bus down while another is loud, so the sound that matters
//! comes through.

const std = @import("std");
const Compressor = @import("Compressor.zig");

/// Call `process` from one thread.
const Ducker = @This();

pub const Params = struct {
    /// Key level that starts ducking, 0 to 1.
    key_threshold: f32 = 0.1,
    /// Time to duck most of the way, milliseconds.
    attack_ms: f32 = 15,
    /// Time to come most of the way back, milliseconds.
    release_ms: f32 = 350,
};

key_threshold: f32,
attack: f32,
release: f32,
gain: f32 = 1,

/// Close enough to the target to stop processing: about -80 dB.
const settled_distance = 1e-4;

pub fn init(params: Params, sample_rate: f32) Ducker {
    return .{
        .key_threshold = params.key_threshold,
        .attack = Compressor.onePole(params.attack_ms, sample_rate),
        .release = Compressor.onePole(params.release_ms, sample_rate),
    };
}

/// Turns interleaved stereo `frames` down in place by `depth` (0 to 1) while
/// `key_level`, the peak of the sound to make way for, passes the threshold.
pub fn process(ducker: *Ducker, frames: []f32, key_level: f32, depth: f32) void {
    const target = if (key_level > ducker.key_threshold) 1 - depth else 1;
    if (target == 1 and ducker.gain == 1) return;
    const speed = if (target < ducker.gain) ducker.attack else ducker.release;
    var frame: usize = 0;
    while (frame + 1 < frames.len) : (frame += 2) {
        ducker.gain += (target - ducker.gain) * speed;
        frames[frame] *= ducker.gain;
        frames[frame + 1] *= ducker.gain;
    }
    if (@abs(target - ducker.gain) < settled_distance) ducker.gain = target;
}

const testing = std.testing;

test "a loud key ducks by the depth, and the bus comes back after it" {
    var ducker: Ducker = .init(.{ .attack_ms = 1, .release_ms = 5 }, 48000);
    var frames: [4800]f32 = @splat(1);
    ducker.process(&frames, 0.5, 0.75);
    try testing.expectApproxEqAbs(0.25, frames[frames.len - 1], 1e-3);
    @memset(&frames, 1);
    ducker.process(&frames, 0, 0.75);
    try testing.expectApproxEqAbs(1, frames[frames.len - 1], 1e-3);
}

test "a quiet key leaves the bus alone" {
    var ducker: Ducker = .init(.{ .key_threshold = 0.1 }, 48000);
    var frames: [480]f32 = @splat(1);
    ducker.process(&frames, 0.05, 1);
    for (frames) |sample| try testing.expectEqual(1, sample);
}

test "ducking ramps, never stepping at once" {
    var ducker: Ducker = .init(.{}, 48000);
    var frames: [480]f32 = @splat(1);
    ducker.process(&frames, 1, 1);
    try testing.expect(frames[0] > 0.99);
    try testing.expect(frames[frames.len - 1] < 0.99);
}
