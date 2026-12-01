//! Encodes samples into an Ogg Opus file (RFC 7845), which the game reads
//! with `audio/OggOpus.zig`. Pre-skip and the end trim make the length exact
//! to the sample, so looped sounds stay gapless.

const std = @import("std");
const opus = @import("opus");

/// The only rate `encode` takes: what Opus decodes to natively.
pub const sample_rate = 48000;

pub const bitrate_kbps_min = 6;
pub const bitrate_kbps_max = 510;

pub const Error = error{
    /// Outside `bitrate_kbps_min` to `bitrate_kbps_max`.
    InvalidBitrate,
    /// libopus refused a setup or a frame.
    EncoderFailed,
} || std.mem.Allocator.Error || std.Io.Writer.Error;

/// 20 ms, Opus's usual frame: shorter ones spend bits on latency a file does not need.
const frame_samples = 960;
/// RFC 6716's limit for one frame.
const packet_bytes_max = 1275;
/// The best quality libopus offers; encoding is offline.
const complexity = 10;

const version = 1;
const channel_mapping_mono_stereo = 0;
const vendor = "ousia assetc";

const page_version = 0;
const flag_first_page = 0x02;
const flag_last_page = 0x04;
/// Pages this long seek coarsely enough for any sound.
const packets_per_page_max = 50;
const page_segments_max = 255;
const segment_bytes_max = 255;
/// Any number works; each file holds a single stream.
const stream_serial = 1;

const Crc = std.hash.crc.Generic(u32, .{
    .polynomial = 0x04c11db7,
    .initial = 0,
    .reflect_input = false,
    .reflect_output = false,
    .xor_output = 0,
});

/// An Ogg Opus file of `samples` (interleaved, 48 kHz, one or two channels,
/// not empty), allocated in `arena`.
pub fn encode(arena: std.mem.Allocator, samples: []const f32, channels: u32, bitrate_kbps: u32) Error![]const u8 {
    if (bitrate_kbps < bitrate_kbps_min or bitrate_kbps > bitrate_kbps_max) return error.InvalidBitrate;
    std.debug.assert(channels == 1 or channels == 2);
    std.debug.assert(samples.len != 0 and samples.len % channels == 0);

    var status: c_int = opus.OPUS_OK;
    const encoder = opus.opus_encoder_create(sample_rate, @intCast(channels), opus.OPUS_APPLICATION_AUDIO, &status) orelse return error.EncoderFailed;
    defer opus.opus_encoder_destroy(encoder);
    try control(encoder, opus.OPUS_SET_BITRATE_REQUEST, @intCast(bitrate_kbps * 1000));
    try control(encoder, opus.OPUS_SET_COMPLEXITY_REQUEST, complexity);
    var lookahead: c_int = 0;
    if (opus.opus_encoder_ctl(encoder, opus.OPUS_GET_LOOKAHEAD_REQUEST, &lookahead) != opus.OPUS_OK) return error.EncoderFailed;
    const pre_skip: u16 = @intCast(lookahead);

    var file: std.Io.Writer.Allocating = .init(arena);
    var pages: PageWriter = .{ .file = &file.writer };
    var head: [19]u8 = undefined;
    writeHead(&head, @intCast(channels), pre_skip);
    try pages.writePage(&.{&head}, 0, flag_first_page);
    try pages.writePage(&.{try tags(arena)}, 0, 0);

    const frames = samples.len / channels;
    // The decoder lags the encoder by `pre_skip`, so the silence after the
    // last sample has to go in too, or the end of the sound stays in the encoder.
    const frames_with_lookahead = frames + pre_skip;
    const packets = std.math.divCeil(usize, frames_with_lookahead, frame_samples) catch unreachable; // frame_samples is not 0
    const padded = try arena.alloc(f32, packets * frame_samples * channels);
    @memcpy(padded[0..samples.len], samples);
    @memset(padded[samples.len..], 0);

    var page_packets: std.ArrayList([]const u8) = .empty;
    var page_segments: usize = 0;
    var granule: u64 = 0;
    for (0..packets) |packet_index| {
        var packet: [packet_bytes_max]u8 = undefined;
        const input = padded[packet_index * frame_samples * channels ..][0 .. frame_samples * channels];
        const bytes = opus.opus_encode_float(encoder, input.ptr, frame_samples, &packet, packet.len);
        if (bytes < 0) return error.EncoderFailed;
        const encoded = try arena.dupe(u8, packet[0..@intCast(bytes)]);

        const segments = encoded.len / segment_bytes_max + 1;
        if (page_segments + segments > page_segments_max or page_packets.items.len == packets_per_page_max) {
            try pages.writePage(page_packets.items, granule, 0);
            page_packets.clearRetainingCapacity();
            page_segments = 0;
        }
        try page_packets.append(arena, encoded);
        page_segments += segments;
        granule += frame_samples;
    }
    // A last page's granule below its packets' total is the end trim.
    try pages.writePage(page_packets.items, frames_with_lookahead, flag_last_page);
    return file.written();
}

fn control(encoder: *opus.OpusEncoder, request: c_int, value: c_int) Error!void {
    if (opus.opus_encoder_ctl(encoder, request, value) != opus.OPUS_OK) return error.EncoderFailed;
}

fn writeHead(head: *[19]u8, channels: u8, pre_skip: u16) void {
    head[0..8].* = "OpusHead".*;
    head[8] = version;
    head[9] = channels;
    std.mem.writeInt(u16, head[10..12], pre_skip, .little);
    std.mem.writeInt(u32, head[12..16], sample_rate, .little);
    std.mem.writeInt(i16, head[16..18], 0, .little);
    head[18] = channel_mapping_mono_stereo;
}

/// The comment header: a vendor string and no comments.
fn tags(arena: std.mem.Allocator) ![]const u8 {
    var packet: std.Io.Writer.Allocating = .init(arena);
    try packet.writer.writeAll("OpusTags");
    try packet.writer.writeInt(u32, vendor.len, .little);
    try packet.writer.writeAll(vendor);
    try packet.writer.writeInt(u32, 0, .little);
    return packet.written();
}

const PageWriter = struct {
    file: *std.Io.Writer,
    sequence: u32 = 0,

    /// One Ogg page holding whole `packets`, which fit its segment table.
    fn writePage(pages: *PageWriter, packets: []const []const u8, granule: u64, flags: u8) !void {
        var page: [27 + page_segments_max + page_segments_max * segment_bytes_max]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&page);
        try writer.writeAll("OggS");
        try writer.writeByte(page_version);
        try writer.writeByte(flags);
        try writer.writeInt(u64, granule, .little);
        try writer.writeInt(u32, stream_serial, .little);
        try writer.writeInt(u32, pages.sequence, .little);
        const crc_offset = writer.end;
        try writer.writeInt(u32, 0, .little);

        var segments: usize = 0;
        for (packets) |packet| segments += packet.len / segment_bytes_max + 1;
        try writer.writeByte(@intCast(segments));
        for (packets) |packet| {
            try writer.splatByteAll(segment_bytes_max, packet.len / segment_bytes_max);
            try writer.writeByte(@intCast(packet.len % segment_bytes_max));
        }
        for (packets) |packet| try writer.writeAll(packet);

        var crc: Crc = .init();
        crc.update(writer.buffered());
        std.mem.writeInt(u32, page[crc_offset..][0..4], crc.final(), .little);
        try pages.file.writeAll(writer.buffered());
        pages.sequence += 1;
    }
};

const testing = std.testing;
const OggOpus = @import("ogg_opus");

/// What a player hears: every frame after the pre-skip, up to the end trim.
fn decode(allocator: std.mem.Allocator, ogg: OggOpus) ![]f32 {
    var status: c_int = opus.OPUS_OK;
    const decoder = opus.opus_decoder_create(sample_rate, ogg.channels, &status).?;
    defer opus.opus_decoder_destroy(decoder);
    var pcm: std.ArrayList(f32) = .empty;
    const scratch = try allocator.create([OggOpus.packet_bytes_max]u8);
    var cursor = ogg.start();
    while (ogg.nextPacket(&cursor, scratch)) |packet| {
        const room = try pcm.addManyAsSlice(allocator, frame_samples * @as(usize, ogg.channels));
        const frames = opus.opus_decode_float(decoder, packet.ptr, @intCast(packet.len), room.ptr, frame_samples, 0);
        try testing.expectEqual(frame_samples, frames);
    }
    const channels: usize = ogg.channels;
    return pcm.items[ogg.pre_skip * channels ..][0..@intCast(ogg.length_frames * channels)];
}

fn sine(allocator: std.mem.Allocator, frames: usize, channels: usize) ![]f32 {
    const samples = try allocator.alloc(f32, frames * channels);
    for (0..frames) |frame| {
        const value: f32 = @floatCast(0.5 * @sin(2 * std.math.pi * 440.0 * @as(f64, @floatFromInt(frame)) / sample_rate));
        for (samples[frame * channels ..][0..channels]) |*sample| sample.* = value;
    }
    return samples;
}

fn rootMeanSquareError(a: []const f32, b: []const f32) f64 {
    var sum: f64 = 0;
    for (a, b) |x, y| sum += (@as(f64, x) - y) * (@as(f64, x) - y);
    return @sqrt(sum / @as(f64, @floatFromInt(a.len)));
}

test "a tone survives encoding at the right position, mono and stereo" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]u32{ 1, 2 }) |channels| {
        const source = try sine(allocator, sample_rate, channels);
        const ogg = try OggOpus.parse(try encode(allocator, source, channels, 96));
        try testing.expectEqual(channels, ogg.channels);
        try testing.expectEqual(sample_rate, ogg.length_frames);
        try testing.expect(ogg.pre_skip > 0);
        const decoded = try decode(allocator, ogg);
        // Off by even a few samples, a 440 Hz tone misses this by far.
        try testing.expect(rootMeanSquareError(decoded[frame_samples * channels ..], source[frame_samples * channels ..]) < 0.02);
    }
}

test "the end of a sound is encoded, not left in the encoder" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = try allocator.alloc(f32, 4800);
    @memset(source, 0);
    @memset(source[4600..], 0.5);
    const decoded = try decode(allocator, try OggOpus.parse(try encode(allocator, source, 1, 96)));
    var tail_peak: f32 = 0;
    for (decoded[4700..]) |sample| tail_peak = @max(tail_peak, @abs(sample));
    try testing.expect(tail_peak > 0.25);
}

test "every length keeps to the sample, across frame and page boundaries" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = try sine(allocator, 5 * sample_rate, 1);
    const lengths = [_]usize{ 1, 311, 312, frame_samples - 1, frame_samples, frame_samples + 1, 2 * frame_samples, packets_per_page_max * frame_samples, packets_per_page_max * frame_samples + 1, 5 * sample_rate };
    for (lengths) |length| {
        const ogg = try OggOpus.parse(try encode(allocator, source[0..length], 1, 96));
        try testing.expectEqual(length, ogg.length_frames);
        try testing.expectEqual(length, (try decode(allocator, ogg)).len);
    }
}

test "a high bitrate overflowing a page's segment table still parses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var random: std.Random.DefaultPrng = .init(1);
    const noise = try allocator.alloc(f32, 2 * sample_rate * 2);
    for (noise) |*sample| sample.* = random.random().float(f32) * 2 - 1;
    const ogg = try OggOpus.parse(try encode(allocator, noise, 2, bitrate_kbps_max));
    try testing.expectEqual(2 * sample_rate, ogg.length_frames);
    try testing.expectEqual(2 * sample_rate * 2, (try decode(allocator, ogg)).len);
}

test "a bitrate Opus cannot use is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const silence: [4]f32 = @splat(0);
    try testing.expectError(error.InvalidBitrate, encode(arena.allocator(), &silence, 1, bitrate_kbps_min - 1));
    try testing.expectError(error.InvalidBitrate, encode(arena.allocator(), &silence, 1, bitrate_kbps_max + 1));
}
