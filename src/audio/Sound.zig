//! A sound file, loaded: decoded to samples in memory when short, so playing
//! it never decodes, or kept as its encoded bytes and decoded as it plays
//! when long. The encoded bytes stay in memory, so the audio thread never
//! touches a file.

const std = @import("std");
const zaudio = @import("zaudio");
const OggOpus = @import("OggOpus.zig");
const OpusReader = @import("OpusReader.zig");
const PcmReader = @import("PcmReader.zig");

/// Immutable once loaded, so any number of readers can share it. Free with
/// `deinit`, after every `Reader` from it.
const Sound = @This();

pub const LoadError = std.mem.Allocator.Error || zaudio.Error || OggOpus.ParseError || OpusReader.CreateError;

/// The formats a sound file can be in.
pub const Format = enum {
    flac,
    opus,
    wav,
    mp3,

    fn extension(format: Format) []const u8 {
        return switch (format) {
            .flac => ".flac",
            .opus => ".opus",
            .wav => ".wav",
            .mp3 => ".mp3",
        };
    }

    /// The format with this extension, one of `extensions`.
    pub fn fromExtension(text: []const u8) Format {
        for (std.enums.values(Format)) |format| {
            if (std.mem.eql(u8, format.extension(), text)) return format;
        }
        unreachable; // `extensions` lists exactly these
    }
};

/// Extensions a sound can have, the order a folder holding several is tried in.
pub const extensions = blk: {
    const formats = std.enums.values(Format);
    var names: [formats.len][]const u8 = undefined;
    for (&names, formats) |*name, format| name.* = format.extension();
    const result = names;
    break :blk result;
};

/// Sounds longer than this stream, seconds: holding one decoded costs about
/// 1 MB per 6 s of stereo, and this is past any weapon or footstep.
const stream_seconds_min = 10;

const decode_chunk_frames = 4096;

/// The rate every sound is converted to as it loads, so the mix never spends
/// time resampling while it plays. Hz.
pub const sample_rate = 48000;

format: Format,
/// The file; empty once decoded to `pcm`.
encoded: []const u8,
/// Interleaved samples; empty while streaming.
pcm: []const f32 = &.{},
channels: u32 = 0,
/// Its length, at `sample_rate`; 0 for a stream that cannot tell.
frames: u64 = 0,

/// One playback position in a sound, for one voice. Free with `deinit`.
pub const Reader = union(enum) {
    pcm: *PcmReader,
    opus: *OpusReader,
    decoder: *zaudio.Decoder,

    /// The reader as miniaudio sees it.
    pub fn dataSource(reader: Reader) *zaudio.DataSource {
        return switch (reader) {
            .pcm => |pcm| pcm.dataSource(),
            .opus => |opus| opus.dataSource(),
            .decoder => |decoder| decoder.asDataSourceMut(),
        };
    }

    pub fn deinit(reader: Reader, gpa: std.mem.Allocator) void {
        switch (reader) {
            .pcm => |pcm| pcm.destroy(gpa),
            .opus => |opus| opus.destroy(gpa),
            .decoder => |decoder| decoder.destroy(),
        }
    }
};

/// Loads the file in `bytes`, allocated with `gpa`, taking ownership of them
/// even on failure. Slow: decodes short sounds whole.
pub fn load(gpa: std.mem.Allocator, bytes: []u8, format: Format) LoadError!Sound {
    errdefer gpa.free(bytes);
    var sound: Sound = .{ .format = format, .encoded = bytes };
    if (try sound.decodeIfShort(gpa)) |pcm| {
        sound.pcm = pcm;
        sound.encoded = &.{};
        gpa.free(bytes);
    }
    return sound;
}

pub fn deinit(sound: *Sound, gpa: std.mem.Allocator) void {
    gpa.free(sound.pcm);
    gpa.free(sound.encoded);
}

/// A new reader at the sound's first frame. Cheap for a decoded sound.
pub fn openReader(sound: *const Sound, gpa: std.mem.Allocator) LoadError!Reader {
    if (sound.encoded.len == 0) {
        return .{ .pcm = try PcmReader.create(gpa, sound.pcm, sound.channels, sample_rate) };
    }
    return sound.encodedReader(gpa);
}

fn encodedReader(sound: *const Sound, gpa: std.mem.Allocator) LoadError!Reader {
    const encoding: zaudio.EncodingFormat = switch (sound.format) {
        .opus => return .{ .opus = try OpusReader.create(gpa, try OggOpus.parse(sound.encoded)) },
        .flac => .flac,
        .wav => .wav,
        .mp3 => .mp3,
    };
    var config: zaudio.Decoder.Config = .init(.float32, 0, sample_rate);
    config.encoding_format = encoding;
    return .{ .decoder = try .createFromMemory(sound.encoded.ptr, sound.encoded.len, config) };
}

/// Fills in the sound's format; returns its samples, or null when it should stream.
fn decodeIfShort(sound: *Sound, gpa: std.mem.Allocator) LoadError!?[]f32 {
    const encoded = try sound.encodedReader(gpa);
    defer encoded.deinit(gpa);
    const source = encoded.dataSource();
    sound.channels = try source.getChannels();
    sound.frames = source.getLengthInPCMFrames() catch 0;
    if (sound.frames > stream_seconds_min * @as(u64, sample_rate)) return null;
    const pcm = try decodeAll(gpa, source, sound.channels, @intCast(sound.frames));
    sound.frames = pcm.len / sound.channels;
    return pcm;
}

/// `frames_expected` only sizes the buffer; decoders may not know the length.
fn decodeAll(gpa: std.mem.Allocator, source: *zaudio.DataSource, channels: u32, frames_expected: usize) LoadError![]f32 {
    var pcm: std.ArrayList(f32) = .empty;
    errdefer pcm.deinit(gpa);
    try pcm.ensureTotalCapacity(gpa, frames_expected * channels);
    while (true) {
        const room = try pcm.addManyAsSlice(gpa, decode_chunk_frames * channels);
        const frames = source.readPCMFrames(room.ptr, decode_chunk_frames) catch |err| switch (err) {
            error.AtEnd => 0,
            else => return err,
        };
        pcm.shrinkRetainingCapacity(pcm.items.len - (decode_chunk_frames - @as(usize, @intCast(frames))) * channels);
        if (frames == 0) return pcm.toOwnedSlice(gpa);
    }
}

const testing = std.testing;
const test_flac = @import("test_flac").data;
const test_opus = @import("test_opus").data;
const test_tone_frames = 19200;

fn loadCopy(bytes: []const u8, format: Format) !Sound {
    return load(testing.allocator, try testing.allocator.dupe(u8, bytes), format);
}

test "the same tone decodes from FLAC and Opus, in time with each other" {
    zaudio.init(testing.allocator);
    defer zaudio.deinit();
    var flac = try loadCopy(test_flac, .flac);
    defer flac.deinit(testing.allocator);
    var opus = try loadCopy(test_opus, .opus);
    defer opus.deinit(testing.allocator);

    try testing.expectEqual(1, opus.channels);
    try testing.expectEqual(test_tone_frames, flac.pcm.len);
    try testing.expectEqual(test_tone_frames, opus.pcm.len);
    var signal: f32 = 0;
    var noise: f32 = 0;
    for (flac.pcm, opus.pcm) |original, coded| {
        signal += original * original;
        noise += (original - coded) * (original - coded);
    }
    // A pre-skip off by even a few frames makes a 880 Hz tone cancel far worse than this.
    try testing.expect(noise < signal * 0.05);
}

fn wavFile(comptime seconds: u32) [44 + seconds * 8000]u8 {
    const data_bytes = seconds * 8000;
    var file: [44 + data_bytes]u8 = @splat(0);
    file[0..4].* = "RIFF".*;
    std.mem.writeInt(u32, file[4..8], 36 + data_bytes, .little);
    file[8..16].* = "WAVEfmt ".*;
    std.mem.writeInt(u32, file[16..20], 16, .little);
    std.mem.writeInt(u16, file[20..22], 1, .little);
    std.mem.writeInt(u16, file[22..24], 1, .little);
    std.mem.writeInt(u32, file[24..28], 8000, .little);
    std.mem.writeInt(u32, file[28..32], 8000, .little);
    std.mem.writeInt(u16, file[32..34], 1, .little);
    std.mem.writeInt(u16, file[34..36], 8, .little);
    file[36..40].* = "data".*;
    std.mem.writeInt(u32, file[40..44], data_bytes, .little);
    return file;
}

test "a long sound keeps its file and decodes per reader, a short one drops it" {
    zaudio.init(testing.allocator);
    defer zaudio.deinit();
    const short_file = comptime wavFile(1);
    var short = try loadCopy(&short_file, .wav);
    defer short.deinit(testing.allocator);
    try testing.expectEqual(sample_rate, short.frames);
    try testing.expectEqual(short.frames * short.channels, short.pcm.len);
    try testing.expectEqual(0, short.encoded.len);

    const long_file = comptime wavFile(stream_seconds_min + 1);
    var long = try loadCopy(&long_file, .wav);
    defer long.deinit(testing.allocator);
    try testing.expectEqual(0, long.pcm.len);
    try testing.expectEqual((stream_seconds_min + 1) * sample_rate, long.frames);
    const one = try long.openReader(testing.allocator);
    defer one.deinit(testing.allocator);
    const two = try long.openReader(testing.allocator);
    defer two.deinit(testing.allocator);
    var out: [64]f32 = undefined;
    try testing.expectEqual(out.len, try one.dataSource().readPCMFrames(&out, out.len));
    try testing.expectEqual(0, try one.dataSource().getCursorInPCMFrames() - out.len);
    try testing.expectEqual(0, try two.dataSource().getCursorInPCMFrames());
}

test "a damaged file fails to load and frees its bytes" {
    zaudio.init(testing.allocator);
    defer zaudio.deinit();
    try testing.expectError(error.InvalidFile, loadCopy("not a sound file", .opus));
    const failed = if (loadCopy("not a sound file", .flac)) |_| false else |_| true;
    try testing.expect(failed);
}
