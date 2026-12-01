//! Plays one voice of a sound already decoded to memory: a miniaudio data
//! source with its own position over samples that all voices share. Used
//! instead of `ma_audio_buffer`, whose heap form copies the samples per voice.

const std = @import("std");
const zaudio = @import("zaudio");
const data_source = @import("data_source.zig");

/// Borrows `samples`, which must outlive it. Allocated by `create`.
const PcmReader = @This();

base: zaudio.DataSourceBase,
samples: []const f32,
channels: u32,
sample_rate: u32,
frame: u64 = 0,

const vtable: zaudio.DataSource.VTable = .{
    .onRead = onRead,
    .onSeek = onSeek,
    .onGetDataFormat = onGetDataFormat,
    .onGetCursor = onGetCursor,
    .onGetLength = onGetLength,
    .onSetLooping = null,
    .flags = .{},
};

/// A reader at the first frame of `samples` (interleaved).
pub fn create(gpa: std.mem.Allocator, samples: []const f32, channels: u32, sample_rate: u32) (std.mem.Allocator.Error || zaudio.Error)!*PcmReader {
    const reader = try gpa.create(PcmReader);
    errdefer gpa.destroy(reader);
    reader.* = .{ .base = undefined, .samples = samples, .channels = channels, .sample_rate = sample_rate };
    try data_source.init(&reader.base, &vtable);
    return reader;
}

pub fn destroy(reader: *PcmReader, gpa: std.mem.Allocator) void {
    data_source.deinit(&reader.base);
    gpa.destroy(reader);
}

/// The reader as miniaudio sees it.
pub fn dataSource(reader: *PcmReader) *zaudio.DataSource {
    return @ptrCast(&reader.base);
}

fn lengthFrames(reader: *const PcmReader) u64 {
    return reader.samples.len / reader.channels;
}

fn fromDataSource(source: *zaudio.DataSource) *PcmReader {
    const base: *zaudio.DataSourceBase = @ptrCast(@alignCast(source));
    return @alignCast(@fieldParentPtr("base", base));
}

fn onRead(source: *zaudio.DataSource, frames_out: ?*anyopaque, frame_count: u64, frames_read: *u64) callconv(.c) zaudio.Result {
    const reader = fromDataSource(source);
    const frames = @min(frame_count, reader.lengthFrames() - reader.frame);
    frames_read.* = frames;
    if (frames == 0) return .at_end;
    if (frames_out) |out| {
        const count: usize = @intCast(frames * reader.channels);
        const first: usize = @intCast(reader.frame * reader.channels);
        const samples_out: [*]f32 = @ptrCast(@alignCast(out));
        @memcpy(samples_out[0..count], reader.samples[first..][0..count]);
    }
    reader.frame += frames;
    return .success;
}

fn onSeek(source: *zaudio.DataSource, frame_index: u64) callconv(.c) zaudio.Result {
    const reader = fromDataSource(source);
    reader.frame = @min(frame_index, reader.lengthFrames());
    return .success;
}

fn onGetDataFormat(source: *zaudio.DataSource, format: ?*zaudio.Format, channels: ?*u32, sample_rate: ?*u32, _: ?[*]zaudio.Channel, _: usize) callconv(.c) zaudio.Result {
    const reader = fromDataSource(source);
    if (format) |out| out.* = .float32;
    if (channels) |out| out.* = reader.channels;
    if (sample_rate) |out| out.* = reader.sample_rate;
    return .success;
}

fn onGetCursor(source: *zaudio.DataSource, cursor: ?*u64) callconv(.c) zaudio.Result {
    if (cursor) |out| out.* = fromDataSource(source).frame;
    return .success;
}

fn onGetLength(source: *zaudio.DataSource, length: ?*u64) callconv(.c) zaudio.Result {
    if (length) |out| out.* = fromDataSource(source).lengthFrames();
    return .success;
}

test "voices over the same samples keep their own positions, and a seek rewinds one" {
    const gpa = std.testing.allocator;
    const samples = [_]f32{ 1, 2, 3, 4, 5, 6 };
    const first = try create(gpa, &samples, 2, 48000);
    defer first.destroy(gpa);
    const second = try create(gpa, &samples, 2, 48000);
    defer second.destroy(gpa);

    var out: [4]f32 = undefined;
    try std.testing.expectEqual(2, try first.dataSource().readPCMFrames(&out, 2));
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 3, 4 }, &out);
    try std.testing.expectEqual(1, try second.dataSource().readPCMFrames(&out, 1));
    try std.testing.expectEqualSlices(f32, &.{ 1, 2 }, out[0..2]);
    try std.testing.expectEqual(1, try first.dataSource().readPCMFrames(&out, 2));
    try std.testing.expectEqualSlices(f32, &.{ 5, 6 }, out[0..2]);
    try std.testing.expectError(error.AtEnd, first.dataSource().readPCMFrames(&out, 2));

    try first.dataSource().seekToPCMFrame(0);
    try std.testing.expectEqual(2, try first.dataSource().readPCMFrames(&out, 2));
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 3, 4 }, &out);
}
