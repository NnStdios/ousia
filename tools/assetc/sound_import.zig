//! FLAC or WAV (decoded with miniaudio) to Ogg Opus at 48 kHz, for builds
//! short on space. Other sources only need to produce the samples `convert`
//! takes. Lossy sources are not converted: encoding twice loses quality.

const std = @import("std");
const zaudio = @import("zaudio");
const opus_encode = @import("opus_encode.zig");

pub const Options = struct {
    /// Target bitrate of the whole stream, kbit/s.
    bitrate_kbps: u32 = default_bitrate_kbps,
};

/// Past what most listeners can tell from lossless, for mono or stereo sound effects.
pub const default_bitrate_kbps = 96;

/// Larger source files are refused: about an hour of stereo FLAC.
const source_bytes_max = 1 << 30;

const decode_chunk_frames = 4096;
const decode_channels_max = 8;

/// Zero crossings of the resampling filter on each side of its centre; the
/// filter's stopband is well below what 16-bit sources can hold.
const sinc_zero_crossings = 32;

pub const Error = error{
    /// More channels than Ogg Opus sounds carry here.
    TooManyChannels,
    /// No audio in the file.
    EmptySound,
} || opus_encode.Error;

/// Decoded audio: interleaved samples, nominally -1 to 1.
const Pcm = struct {
    samples: []const f32,
    channels: u32,
    sample_rate: u32,
};

/// Converts the sound at `input` to an Ogg Opus file, allocated in `arena`.
pub fn importFile(arena: std.mem.Allocator, io: std.Io, input: []const u8, options: Options, diagnostics: *std.Io.Writer) ![]const u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, input, arena, .limited(source_bytes_max));
    return convert(arena, bytes, options) catch |err| {
        switch (err) {
            error.TooManyChannels => try diagnostics.print("{s}: only mono and stereo sounds convert to Opus\n", .{input}),
            error.EmptySound => try diagnostics.print("{s}: no audio in the file\n", .{input}),
            else => {},
        }
        return err;
    };
}

/// Converts a FLAC or WAV file held in memory. Keeps its length to the
/// sample at 48 kHz, so loops stay gapless.
pub fn convert(arena: std.mem.Allocator, bytes: []const u8, options: Options) ![]const u8 {
    const pcm = try decode(arena, bytes);
    if (pcm.channels > 2) return error.TooManyChannels;
    if (pcm.samples.len == 0) return error.EmptySound;
    const samples = try resample(arena, pcm);
    return opus_encode.encode(arena, samples, pcm.channels, options.bitrate_kbps);
}

fn decode(arena: std.mem.Allocator, bytes: []const u8) !Pcm {
    zaudio.init(arena);
    defer zaudio.deinit();
    const decoder = try zaudio.Decoder.createFromMemory(bytes.ptr, bytes.len, .init(.float32, 0, 0));
    defer decoder.destroy();
    var format: zaudio.Format = undefined;
    var channels: u32 = undefined;
    var sample_rate: u32 = undefined;
    try decoder.getDataFormat(&format, &channels, &sample_rate, &.{});
    if (channels > decode_channels_max) return error.TooManyChannels;

    var samples: std.ArrayList(f32) = .empty;
    var chunk: [decode_chunk_frames * decode_channels_max]f32 = undefined;
    while (true) {
        const frames = decoder.readPCMFrames(&chunk, decode_chunk_frames) catch |err| switch (err) {
            error.AtEnd => break,
            else => return err,
        };
        if (frames == 0) break;
        try samples.appendSlice(arena, chunk[0 .. @as(usize, @intCast(frames)) * channels]);
    }
    return .{ .samples = samples.items, .channels = channels, .sample_rate = sample_rate };
}

/// The samples at Opus's native rate: a Blackman-windowed sinc, offline so it
/// can favour quality over speed. Silence is assumed past both ends.
fn resample(arena: std.mem.Allocator, pcm: Pcm) ![]const f32 {
    if (pcm.sample_rate == opus_encode.sample_rate) return pcm.samples;
    const channels: usize = pcm.channels;
    const frames_in = pcm.samples.len / channels;
    const frames_out = std.math.divCeil(u64, @as(u64, frames_in) * opus_encode.sample_rate, pcm.sample_rate) catch unreachable; // sample_rate is not 0
    const out = try arena.alloc(f32, @intCast(frames_out * channels));

    const step = @as(f64, @floatFromInt(pcm.sample_rate)) / opus_encode.sample_rate;
    const cutoff = @min(1, 1 / step);
    const half_width = sinc_zero_crossings / cutoff;
    for (0..@intCast(frames_out)) |frame| {
        const center = @as(f64, @floatFromInt(frame)) * step;
        const first: usize = @intFromFloat(@max(0, @ceil(center - half_width)));
        const last = @min(frames_in - 1, @as(usize, @intFromFloat(@floor(center + half_width))));
        const frame_out = out[frame * channels ..][0..channels];
        @memset(frame_out, 0);
        for (first..last + 1) |source| {
            const offset = @as(f64, @floatFromInt(source)) - center;
            const weight: f32 = @floatCast(cutoff * sinc(offset * cutoff) * blackman(offset / half_width));
            for (frame_out, pcm.samples[source * channels ..][0..channels]) |*sample, input| sample.* += weight * input;
        }
    }
    return out;
}

fn sinc(x: f64) f64 {
    if (x == 0) return 1;
    const angle = std.math.pi * x;
    return @sin(angle) / angle;
}

/// The Blackman window at `x`, from -1 to 1.
fn blackman(x: f64) f64 {
    const angle = std.math.pi * x;
    return 0.42 + 0.5 * @cos(angle) + 0.08 * @cos(2 * angle);
}

const testing = std.testing;
const OggOpus = @import("ogg_opus");

fn sine(allocator: std.mem.Allocator, frames: usize, frequency: f64, rate: f64) ![]f32 {
    const samples = try allocator.alloc(f32, frames);
    for (samples, 0..) |*sample, i| {
        sample.* = @floatCast(@sin(2 * std.math.pi * frequency * @as(f64, @floatFromInt(i)) / rate));
    }
    return samples;
}

fn rootMeanSquareError(a: []const f32, b: []const f32) f64 {
    var sum: f64 = 0;
    for (a, b) |x, y| sum += (@as(f64, x) - y) * (@as(f64, x) - y);
    return @sqrt(sum / @as(f64, @floatFromInt(a.len)));
}

/// A 16-bit WAV file of the interleaved `samples`.
fn wavFile(allocator: std.mem.Allocator, samples: []const f32, channels: u16, rate: u32) ![]const u8 {
    var file: std.Io.Writer.Allocating = .init(allocator);
    const w = &file.writer;
    const data_bytes: u32 = @intCast(samples.len * 2);
    try w.writeAll("RIFF");
    try w.writeInt(u32, 36 + data_bytes, .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, 16, .little);
    try w.writeInt(u16, 1, .little);
    try w.writeInt(u16, channels, .little);
    try w.writeInt(u32, rate, .little);
    try w.writeInt(u32, rate * channels * 2, .little);
    try w.writeInt(u16, channels * 2, .little);
    try w.writeInt(u16, 16, .little);
    try w.writeAll("data");
    try w.writeInt(u32, data_bytes, .little);
    for (samples) |sample| try w.writeInt(i16, @intFromFloat(sample * 32767), .little);
    return file.written();
}

test "resampling keeps a tone and leaves 48 kHz sources alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = try sine(allocator, 44100, 1000, 44100);
    const out = try resample(allocator, .{ .samples = source, .channels = 1, .sample_rate = 44100 });
    try testing.expectEqual(48000, out.len);
    const expected = try sine(allocator, 48000, 1000, 48000);
    // The ends ring against the silence assumed past them.
    try testing.expect(rootMeanSquareError(out[1000..47000], expected[1000..47000]) < 1e-3);

    const same = try resample(allocator, .{ .samples = source, .channels = 1, .sample_rate = 48000 });
    try testing.expectEqual(source.ptr, same.ptr);
}

test "resampling keeps the length of a sound that does not divide evenly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = try sine(allocator, 1001, 100, 44100);
    const out = try resample(allocator, .{ .samples = source, .channels = 1, .sample_rate = 44100 });
    try testing.expectEqual(1090, out.len);
}

test "resampling down removes what the lower rate cannot hold" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = try sine(allocator, 96000, 30000, 96000);
    const out = try resample(allocator, .{ .samples = source, .channels = 1, .sample_rate = 96000 });
    const silence = try allocator.alloc(f32, out.len);
    @memset(silence, 0);
    try testing.expect(rootMeanSquareError(out[1000 .. out.len - 1000], silence[1000 .. out.len - 1000]) < 1e-3);
}

test "stereo stays stereo through resampling" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const left = try sine(allocator, 4410, 500, 44100);
    const source = try allocator.alloc(f32, left.len * 2);
    for (left, 0..) |sample, i| {
        source[i * 2] = sample;
        source[i * 2 + 1] = 0;
    }
    const out = try resample(allocator, .{ .samples = source, .channels = 2, .sample_rate = 44100 });
    var right_peak: f32 = 0;
    var left_peak: f32 = 0;
    for (0..out.len / 2) |frame| {
        left_peak = @max(left_peak, @abs(out[frame * 2]));
        right_peak = @max(right_peak, @abs(out[frame * 2 + 1]));
    }
    try testing.expect(left_peak > 0.9);
    try testing.expectEqual(0, right_peak);
}

test "a FLAC source converts with its length kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const file = try convert(allocator, @import("test_flac").data, .{});
    const ogg = try OggOpus.parse(file);
    const pcm = try decode(allocator, @import("test_flac").data);
    try testing.expectEqual(pcm.samples.len / pcm.channels, ogg.length_frames);
    try testing.expect(file.len < @import("test_flac").data.len);
}

test "a WAV source at another rate converts to 48 kHz" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const wav = try wavFile(allocator, try sine(allocator, 22050, 440, 44100), 1, 44100);
    const ogg = try OggOpus.parse(try convert(allocator, wav, .{ .bitrate_kbps = 64 }));
    try testing.expectEqual(1, ogg.channels);
    try testing.expectEqual(24000, ogg.length_frames);
}

test "sounds Opus cannot carry here are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const zeros = try allocator.alloc(f32, 300);
    @memset(zeros, 0);
    try testing.expectError(error.TooManyChannels, convert(allocator, try wavFile(allocator, zeros, 3, 48000), .{}));
    try testing.expectError(error.EmptySound, convert(allocator, try wavFile(allocator, &.{}, 1, 48000), .{}));
}
