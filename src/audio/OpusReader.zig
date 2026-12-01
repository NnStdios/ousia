//! Decodes an Ogg Opus file with libopus as a miniaudio data source, which
//! miniaudio cannot do itself. Packets decode as they are needed, on
//! whichever thread reads: no file access, no allocation, and no logging, so
//! the audio thread may read it.

const std = @import("std");
const opus = @import("opus");
const zaudio = @import("zaudio");
const OggOpus = @import("OggOpus.zig");
const data_source = @import("data_source.zig");

/// Borrows the file behind `ogg`. Allocated by `create`.
const OpusReader = @This();

pub const CreateError = std.mem.Allocator.Error || zaudio.Error || error{DecoderFailed};

/// Opus always decodes to this rate when asked, whatever the source had.
pub const sample_rate = 48000;

/// Frames in the longest Opus packet, 120 ms.
const packet_frames_max = sample_rate * 120 / 1000;
const channels_max = 2;
/// `OggOpus.output_gain` units per dB.
const gain_units_per_db = 256.0;

base: zaudio.DataSourceBase,
ogg: OggOpus,
decoder: *opus.OpusDecoder,
/// Multiplies decoded samples: the file's output gain, which RFC 7845 requires.
gain: f32,
cursor: OggOpus.Cursor,
/// Playable frames handed out so far.
frame: u64 = 0,
/// Decoded frames still to throw away before `frame` counts up.
frames_to_skip: u64,
/// `pcm` holds decoded samples from here to `buffered_end`.
buffered_start: usize = 0,
buffered_end: usize = 0,
packet: [OggOpus.packet_bytes_max]u8 = undefined,
pcm: [packet_frames_max * channels_max]f32 = undefined,

const vtable: zaudio.DataSource.VTable = .{
    .onRead = onRead,
    .onSeek = onSeek,
    .onGetDataFormat = onGetDataFormat,
    .onGetCursor = onGetCursor,
    .onGetLength = onGetLength,
    .onSetLooping = null,
    .flags = .{},
};

/// A reader at the first playable frame of `ogg`.
pub fn create(gpa: std.mem.Allocator, ogg: OggOpus) CreateError!*OpusReader {
    var status: c_int = opus.OPUS_OK;
    const decoder = opus.opus_decoder_create(sample_rate, ogg.channels, &status) orelse return error.DecoderFailed;
    errdefer opus.opus_decoder_destroy(decoder);
    const reader = try gpa.create(OpusReader);
    errdefer gpa.destroy(reader);
    reader.* = .{
        .base = undefined,
        .ogg = ogg,
        .decoder = decoder,
        .gain = std.math.pow(f32, 10, @as(f32, @floatFromInt(ogg.output_gain)) / gain_units_per_db / 20),
        .cursor = ogg.start(),
        .frames_to_skip = ogg.pre_skip,
    };
    try data_source.init(&reader.base, &vtable);
    return reader;
}

pub fn destroy(reader: *OpusReader, gpa: std.mem.Allocator) void {
    data_source.deinit(&reader.base);
    opus.opus_decoder_destroy(reader.decoder);
    gpa.destroy(reader);
}

/// The reader as miniaudio sees it.
pub fn dataSource(reader: *OpusReader) *zaudio.DataSource {
    return @ptrCast(&reader.base);
}

/// Decodes the next packet into `pcm`; false at the end of the stream, or on
/// a packet libopus refuses (a damaged one with a valid page checksum).
fn decodeNext(reader: *OpusReader) bool {
    const packet = reader.ogg.nextPacket(&reader.cursor, &reader.packet) orelse return false;
    const frames = opus.opus_decode_float(reader.decoder, packet.ptr, @intCast(packet.len), &reader.pcm, packet_frames_max, 0);
    if (frames < 0) return false;
    const channels: usize = reader.ogg.channels;
    const decoded: usize = @intCast(frames);
    const skipped: usize = @intCast(@min(reader.frames_to_skip, decoded));
    reader.frames_to_skip -= skipped;
    reader.buffered_start = skipped * channels;
    reader.buffered_end = decoded * channels;
    if (reader.gain != 1) {
        for (reader.pcm[reader.buffered_start..reader.buffered_end]) |*sample| sample.* *= reader.gain;
    }
    return true;
}

fn read(reader: *OpusReader, samples_out: ?[*]f32, frame_count: u64) u64 {
    const channels: usize = reader.ogg.channels;
    var done: u64 = 0;
    while (done < frame_count and reader.frame < reader.ogg.length_frames) {
        const buffered = (reader.buffered_end - reader.buffered_start) / channels;
        if (buffered == 0) {
            if (!reader.decodeNext()) break;
            continue;
        }
        // The end trim: the last packet usually decodes past the end of the audio.
        const frames: usize = @intCast(@min(frame_count - done, buffered, reader.ogg.length_frames - reader.frame));
        if (samples_out) |out| {
            const count = frames * channels;
            const out_start: usize = @intCast(done * channels);
            @memcpy(out[out_start..][0..count], reader.pcm[reader.buffered_start..][0..count]);
        }
        reader.buffered_start += frames * channels;
        reader.frame += frames;
        done += frames;
    }
    return done;
}

/// Restarts decoding and drops frames up to `frame_index`. Loops only ever
/// come back to 0; a seek deep into a long file decodes all that comes before.
fn seek(reader: *OpusReader, frame_index: u64) void {
    _ = opus.opus_decoder_ctl(reader.decoder, opus.OPUS_RESET_STATE);
    const target = @min(frame_index, reader.ogg.length_frames);
    reader.cursor = reader.ogg.start();
    reader.frame = target;
    reader.frames_to_skip = reader.ogg.pre_skip + target;
    reader.buffered_start = 0;
    reader.buffered_end = 0;
}

fn fromDataSource(source: *zaudio.DataSource) *OpusReader {
    const base: *zaudio.DataSourceBase = @ptrCast(@alignCast(source));
    return @alignCast(@fieldParentPtr("base", base));
}

fn onRead(source: *zaudio.DataSource, frames_out: ?*anyopaque, frame_count: u64, frames_read: *u64) callconv(.c) zaudio.Result {
    const samples_out: ?[*]f32 = @ptrCast(@alignCast(frames_out));
    frames_read.* = fromDataSource(source).read(samples_out, frame_count);
    return if (frames_read.* == 0) .at_end else .success;
}

fn onSeek(source: *zaudio.DataSource, frame_index: u64) callconv(.c) zaudio.Result {
    fromDataSource(source).seek(frame_index);
    return .success;
}

fn onGetDataFormat(source: *zaudio.DataSource, format: ?*zaudio.Format, channels: ?*u32, rate: ?*u32, _: ?[*]zaudio.Channel, _: usize) callconv(.c) zaudio.Result {
    if (format) |out| out.* = .float32;
    if (channels) |out| out.* = fromDataSource(source).ogg.channels;
    if (rate) |out| out.* = sample_rate;
    return .success;
}

fn onGetCursor(source: *zaudio.DataSource, cursor: ?*u64) callconv(.c) zaudio.Result {
    if (cursor) |out| out.* = fromDataSource(source).frame;
    return .success;
}

fn onGetLength(source: *zaudio.DataSource, length: ?*u64) callconv(.c) zaudio.Result {
    if (length) |out| out.* = fromDataSource(source).ogg.length_frames;
    return .success;
}

const testing = std.testing;
const test_tone = @import("test_opus").data;

fn readAll(reader: *OpusReader, out: []f32) !usize {
    var total: usize = 0;
    while (true) {
        const frames = reader.dataSource().readPCMFrames(out[total..].ptr, 777) catch |err| switch (err) {
            error.AtEnd => return total,
            else => return err,
        };
        total += @intCast(frames);
    }
}

test "a rewind plays the same samples, frame for frame, for gapless loops" {
    const reader = try create(testing.allocator, try OggOpus.parse(test_tone));
    defer reader.destroy(testing.allocator);
    const first = try testing.allocator.alloc(f32, 40000);
    defer testing.allocator.free(first);
    const again = try testing.allocator.alloc(f32, 40000);
    defer testing.allocator.free(again);

    const frames = try readAll(reader, first);
    try testing.expectEqual(19200, frames);
    try reader.dataSource().seekToPCMFrame(0);
    try testing.expectEqual(frames, try readAll(reader, again));
    try testing.expectEqualSlices(f32, first[0..frames], again[0..frames]);
}

test "a seek lands on the same sample as reading there, after the decoder settles" {
    const reader = try create(testing.allocator, try OggOpus.parse(test_tone));
    defer reader.destroy(testing.allocator);
    const all = try testing.allocator.alloc(f32, 40000);
    defer testing.allocator.free(all);
    _ = try readAll(reader, all);

    const target = 9600;
    try reader.dataSource().seekToPCMFrame(target);
    var out: [100]f32 = undefined;
    try testing.expectEqual(out.len, try reader.dataSource().readPCMFrames(&out, out.len));
    try testing.expectEqualSlices(f32, all[target..][0..out.len], &out);
}

test "the output gain scales what decodes" {
    const plain = try create(testing.allocator, try OggOpus.parse(test_tone));
    defer plain.destroy(testing.allocator);
    var ogg = try OggOpus.parse(test_tone);
    ogg.output_gain = 6 * 256;
    const louder = try create(testing.allocator, ogg);
    defer louder.destroy(testing.allocator);

    var quiet_samples: [2000]f32 = undefined;
    var loud_samples: [2000]f32 = undefined;
    _ = try plain.dataSource().readPCMFrames(&quiet_samples, quiet_samples.len);
    _ = try louder.dataSource().readPCMFrames(&loud_samples, loud_samples.len);
    const expected = std.math.pow(f32, 10, 6.0 / 20.0);
    try testing.expectApproxEqRel(quiet_samples[1000] * expected, loud_samples[1000], 0.001);
}
