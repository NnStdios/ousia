//! Evens out a bus: past a threshold, loud sound is turned down by a ratio.

const std = @import("std");

/// Stereo-linked, so the image never shifts. Call `process` from one thread.
const Compressor = @This();

pub const Params = struct {
    /// Level where turning down starts, dB below full scale.
    threshold_db: f32 = -12,
    /// Input dB past the threshold per output dB; 1 changes nothing.
    ratio: f32 = 3,
    /// Time to reach most of a new reduction, milliseconds.
    attack_ms: f32 = 5,
    /// Time to let most of a reduction go, milliseconds.
    release_ms: f32 = 120,
};

const inaudible_reduction_db = 1e-3;
/// Frames between gain updates, ramped in between: the logarithms cost far too
/// much per sample, and 0.33 ms is well inside the fastest attack.
const control_frames = 16;

threshold_db: f32,
threshold_linear: f32,
slope: f32,
attack: f32,
release: f32,
reduction_db: f32 = 0,
gain: f32 = 1,

pub fn init(params: Params, sample_rate: f32) Compressor {
    const control_rate = sample_rate / control_frames;
    return .{
        .threshold_db = params.threshold_db,
        .threshold_linear = std.math.pow(f32, 10, params.threshold_db / 20),
        .slope = 1 - 1 / params.ratio,
        .attack = onePole(params.attack_ms, control_rate),
        .release = onePole(params.release_ms, control_rate),
    };
}

/// The share of the distance to its target a smoothed value covers per frame.
pub fn onePole(time_ms: f32, sample_rate: f32) f32 {
    return 1 - @exp(-1000 / (time_ms * sample_rate));
}

/// Applies the reduction in place to interleaved stereo `frames`.
pub fn process(compressor: *Compressor, frames: []f32) void {
    var rest = frames;
    while (rest.len > 0) {
        const count = @min(rest.len, control_frames * 2);
        compressor.processChunk(rest[0..count]);
        rest = rest[count..];
    }
}

fn processChunk(compressor: *Compressor, chunk: []f32) void {
    var peak: f32 = 0;
    for (chunk) |sample| peak = @max(peak, @abs(sample));
    if (peak <= compressor.threshold_linear and compressor.reduction_db == 0) return;

    const target = compressor.targetReduction(peak);
    const speed = if (target > compressor.reduction_db) compressor.attack else compressor.release;
    compressor.reduction_db += (target - compressor.reduction_db) * speed;
    if (compressor.reduction_db < inaudible_reduction_db) compressor.reduction_db = 0;

    const gain = if (compressor.reduction_db == 0) 1 else std.math.pow(f32, 10, -compressor.reduction_db / 20);
    const frame_count: f32 = @floatFromInt(chunk.len / 2);
    const step = (gain - compressor.gain) / frame_count;
    var frame: usize = 0;
    while (frame + 1 < chunk.len) : (frame += 2) {
        compressor.gain += step;
        chunk[frame] *= compressor.gain;
        chunk[frame + 1] *= compressor.gain;
    }
    compressor.gain = gain;
}

fn targetReduction(compressor: Compressor, peak: f32) f32 {
    if (peak <= 0) return 0;
    const over_db = 20 * std.math.log10(peak) - compressor.threshold_db;
    return @max(over_db, 0) * compressor.slope;
}

const testing = std.testing;

fn fill(frames: []f32, value: f32) void {
    @memset(frames, value);
}

test "a steady level past the threshold settles at the ratio" {
    var compressor: Compressor = .init(.{ .threshold_db = -12, .ratio = 3, .attack_ms = 1, .release_ms = 10 }, 48000);
    var frames: [9600]f32 = undefined;
    fill(&frames, 1);
    compressor.process(&frames);
    // 12 dB over at a ratio of 3 leaves 4 dB over, so the output sits at -8 dB.
    try testing.expectApproxEqAbs(std.math.pow(f32, 10, -8.0 / 20.0), frames[frames.len - 1], 1e-3);
}

test "sound under the threshold passes untouched" {
    var compressor: Compressor = .init(.{ .threshold_db = -12 }, 48000);
    var frames: [960]f32 = undefined;
    fill(&frames, 0.2);
    compressor.process(&frames);
    for (frames) |sample| try testing.expectEqual(0.2, sample);
}

test "a ratio of 1 changes nothing, however loud" {
    var compressor: Compressor = .init(.{ .ratio = 1 }, 48000);
    var frames: [960]f32 = undefined;
    fill(&frames, 1);
    compressor.process(&frames);
    for (frames) |sample| try testing.expectEqual(1, sample);
}

test "a loud left channel turns the right down with it" {
    var compressor: Compressor = .init(.{ .attack_ms = 0.1 }, 48000);
    var frames: [960]f32 = undefined;
    for (0..frames.len / 2) |frame| {
        frames[frame * 2] = 1;
        frames[frame * 2 + 1] = 0.1;
    }
    compressor.process(&frames);
    try testing.expectApproxEqAbs(frames[958] * 0.1, frames[959], 1e-6);
    try testing.expect(frames[959] < 0.1);
}

test "the reduction grows quickly and lets go slowly" {
    var compressor: Compressor = .init(.{ .attack_ms = 1, .release_ms = 100 }, 48000);
    var loud: [480]f32 = undefined;
    fill(&loud, 1);
    compressor.process(&loud);
    const settled = compressor.reduction_db;
    try testing.expect(settled > 7);
    var quiet: [480]f32 = undefined;
    fill(&quiet, 0.01);
    compressor.process(&quiet);
    try testing.expect(compressor.reduction_db > settled * 0.8);
}

test "splitting a run into blocks changes nothing" {
    var whole: Compressor = .init(.{}, 48000);
    var split: Compressor = .init(.{}, 48000);
    var a: [512]f32 = undefined;
    var b: [512]f32 = undefined;
    for (&a, 0..) |*sample, i| sample.* = @sin(@as(f32, @floatFromInt(i / 2)) * 0.1);
    b = a;
    whole.process(&a);
    split.process(b[0..128]);
    split.process(b[128..256]);
    split.process(b[256..]);
    try testing.expectEqualSlices(f32, &a, &b);
}
