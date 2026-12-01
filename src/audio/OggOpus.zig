//! Finds the Opus packets in an Ogg Opus file held in memory (RFC 7845, over
//! the Ogg pages of RFC 3533). `parse` checks every page once, so reading
//! packets later, on the audio thread, cannot fail on a bad file.

const std = @import("std");

/// Borrows `bytes`, which must outlive it. Plain data: copy it freely.
const OggOpus = @This();

pub const ParseError = error{
    /// Not an Ogg Opus file: a damaged page, or no audio after the headers.
    InvalidFile,
    /// A later version of the format, or more than two channels.
    Unsupported,
};

/// Room for the largest Opus packet: 120 ms of 2.5 ms frames at 1275 bytes
/// each, plus its header, rounded up.
pub const packet_bytes_max = 1 << 16;

/// Where `nextPacket` continues from.
pub const Cursor = struct {
    page_offset: usize,
    segment: usize = 0,
    body_offset: usize = 0,
};

const Crc = std.hash.crc.Generic(u32, .{
    .polynomial = 0x04c11db7,
    .initial = 0,
    .reflect_input = false,
    .reflect_output = false,
    .xor_output = 0,
});

const page_magic = "OggS";
const page_version = 0;
const page_header_bytes = 27;
const page_crc_offset = 22;
const flag_first_page = 0x02;
const flag_last_page = 0x04;
/// A page's granule position when no packet ends on it.
const no_granule = std.math.maxInt(u64);
/// A lacing value below this ends a packet.
const segment_bytes_max = 255;

const head_magic = "OpusHead";
const head_bytes = 19;
const version_major_mask = 0xf0;
const channel_mapping_mono_stereo = 0;

const Page = struct {
    flags: u8,
    granule: u64,
    serial: u32,
    lacing: []const u8,
    body: []const u8,
    end: usize,

    /// Whether a packet ends on this page, rather than only passing through.
    fn endsPacket(page: Page) bool {
        const full_segment = [_]u8{segment_bytes_max};
        return std.mem.findNone(u8, page.lacing, &full_segment) != null;
    }
};

bytes: []const u8,
serial: u32,
channels: u8,
/// Decoded frames to drop at the start: the decoder's warm-up, not audio.
pre_skip: u16,
/// Gain the file asks for, in 1/256 dB.
output_gain: i16,
audio_start: usize,
audio_end: usize,
/// Playable frames at 48 kHz, after the pre-skip and the end trim.
length_frames: u64,

/// Checks the whole of `bytes`. Reads only the first logical stream, and
/// ignores pages of any other stream multiplexed with it.
pub fn parse(bytes: []const u8) ParseError!OggOpus {
    const first = try checkedPage(bytes, 0);
    const head = first.body;
    if (first.flags & flag_first_page == 0 or head.len < head_bytes or !std.mem.startsWith(u8, head, head_magic)) {
        return error.InvalidFile;
    }
    const channels = head[9];
    if (head[8] & version_major_mask != 0 or head[18] != channel_mapping_mono_stereo or channels < 1 or channels > 2) {
        return error.Unsupported;
    }
    var ogg: OggOpus = .{
        .bytes = bytes,
        .serial = first.serial,
        .channels = channels,
        .pre_skip = std.mem.readInt(u16, head[10..12], .little),
        .output_gain = std.mem.readInt(i16, head[16..18], .little),
        .audio_start = 0,
        .audio_end = bytes.len,
        .length_frames = 0,
    };

    var offset = first.end;
    var packet_bytes: usize = 0;
    var end_granule: ?u64 = null;
    while (offset < bytes.len) {
        const page = try checkedPage(bytes, offset);
        offset = page.end;
        if (page.serial != ogg.serial) continue;
        if (ogg.audio_start == 0) {
            // RFC 7845: the comment header may span pages, and audio starts on a fresh page.
            if (page.endsPacket()) ogg.audio_start = offset;
            continue;
        }
        for (page.lacing) |size| {
            packet_bytes += size;
            if (packet_bytes > packet_bytes_max) return error.InvalidFile;
            if (size < segment_bytes_max) packet_bytes = 0;
        }
        if (page.granule != no_granule) end_granule = page.granule;
        if (page.flags & flag_last_page != 0) {
            ogg.audio_end = offset;
            break;
        }
    }
    ogg.length_frames = (end_granule orelse return error.InvalidFile) -| ogg.pre_skip;
    return ogg;
}

/// A cursor at the first audio packet.
pub fn start(ogg: OggOpus) Cursor {
    return .{ .page_offset = ogg.audio_start };
}

/// The next packet, assembled into `scratch`, or null after the last.
pub fn nextPacket(ogg: OggOpus, cursor: *Cursor, scratch: *[packet_bytes_max]u8) ?[]const u8 {
    var len: usize = 0;
    while (cursor.page_offset < ogg.audio_end) {
        const page = pageAt(ogg.bytes, cursor.page_offset) catch unreachable; // `parse` checked every page
        if (page.serial == ogg.serial) {
            while (cursor.segment < page.lacing.len) {
                const size = page.lacing[cursor.segment];
                @memcpy(scratch[len..][0..size], page.body[cursor.body_offset..][0..size]);
                len += size;
                cursor.body_offset += size;
                cursor.segment += 1;
                if (size < segment_bytes_max) return scratch[0..len];
            }
        }
        cursor.* = .{ .page_offset = page.end };
    }
    return null;
}

fn checkedPage(bytes: []const u8, offset: usize) ParseError!Page {
    const page = try pageAt(bytes, offset);
    const whole = bytes[offset..page.end];
    var crc: Crc = .init();
    crc.update(whole[0..page_crc_offset]);
    crc.update(&.{ 0, 0, 0, 0 });
    crc.update(whole[page_crc_offset + 4 ..]);
    if (crc.final() != std.mem.readInt(u32, whole[page_crc_offset..][0..4], .little)) return error.InvalidFile;
    return page;
}

fn pageAt(bytes: []const u8, offset: usize) ParseError!Page {
    if (bytes.len - offset < page_header_bytes) return error.InvalidFile;
    const header = bytes[offset..][0..page_header_bytes];
    if (!std.mem.eql(u8, header[0..page_magic.len], page_magic) or header[4] != page_version) return error.InvalidFile;
    const lacing_start = offset + page_header_bytes;
    const body_start = lacing_start + header[26];
    if (body_start > bytes.len) return error.InvalidFile;
    const lacing = bytes[lacing_start..body_start];
    var body_bytes: usize = 0;
    for (lacing) |size| body_bytes += size;
    if (body_bytes > bytes.len - body_start) return error.InvalidFile;
    return .{
        .flags = header[5],
        .granule = std.mem.readInt(u64, header[6..14], .little),
        .serial = std.mem.readInt(u32, header[14..18], .little),
        .lacing = lacing,
        .body = bytes[body_start..][0..body_bytes],
        .end = body_start + body_bytes,
    };
}

const testing = std.testing;
const test_tone = @import("test_opus").data;
const test_tone_frames = 19200;

fn appendPage(list: *std.ArrayList(u8), flags: u8, granule: u64, lacing: []const u8, body: []const u8) !void {
    const start_offset = list.items.len;
    try list.appendSlice(testing.allocator, page_magic);
    try list.appendSlice(testing.allocator, &.{ page_version, flags });
    var numbers: [20]u8 = @splat(0);
    std.mem.writeInt(u64, numbers[0..8], granule, .little);
    std.mem.writeInt(u32, numbers[8..12], 7, .little);
    try list.appendSlice(testing.allocator, &numbers);
    try list.append(testing.allocator, @intCast(lacing.len));
    try list.appendSlice(testing.allocator, lacing);
    try list.appendSlice(testing.allocator, body);
    const crc = Crc.hash(list.items[start_offset..]);
    std.mem.writeInt(u32, list.items[start_offset + page_crc_offset ..][0..4], crc, .little);
}

fn appendHeaders(list: *std.ArrayList(u8), channels: u8, version: u8) !void {
    var head: [head_bytes]u8 = @splat(0);
    head[0..8].* = head_magic.*;
    head[8] = version;
    head[9] = channels;
    std.mem.writeInt(u16, head[10..12], 312, .little);
    std.mem.writeInt(i16, head[16..18], -256, .little);
    try appendPage(list, flag_first_page, 0, &.{head_bytes}, &head);
    try appendPage(list, 0, 0, &.{8}, "OpusTags");
}

test "the test tone's frames and head are read from a file a real muxer wrote" {
    const ogg = try parse(test_tone);
    try testing.expectEqual(1, ogg.channels);
    try testing.expectEqual(test_tone_frames, ogg.length_frames);
    var cursor = ogg.start();
    var scratch: [packet_bytes_max]u8 = undefined;
    var packets: usize = 0;
    while (ogg.nextPacket(&cursor, &scratch)) |packet| {
        try testing.expect(packet.len > 0);
        packets += 1;
    }
    try testing.expect(packets >= test_tone_frames / 960);
}

test "a packet spanning two pages comes back whole, between packets on either side" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try appendHeaders(&list, 2, 1);
    const spanning: [300]u8 = @splat('s');
    try appendPage(&list, 0, no_granule, &.{ 1, 255 }, "a" ++ spanning[0..255]);
    try appendPage(&list, flag_last_page, 1312, &.{ 45, 1 }, spanning[255..] ++ "b");
    const ogg = try parse(list.items);
    try testing.expectEqual(2, ogg.channels);
    try testing.expectEqual(-256, ogg.output_gain);
    try testing.expectEqual(1000, ogg.length_frames);

    var cursor = ogg.start();
    var scratch: [packet_bytes_max]u8 = undefined;
    try testing.expectEqualStrings("a", ogg.nextPacket(&cursor, &scratch).?);
    try testing.expectEqualSlices(u8, &spanning, ogg.nextPacket(&cursor, &scratch).?);
    try testing.expectEqualStrings("b", ogg.nextPacket(&cursor, &scratch).?);
    try testing.expectEqual(null, ogg.nextPacket(&cursor, &scratch));
}

test "a comment header spanning pages is skipped" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    var head: [head_bytes]u8 = @splat(0);
    head[0..8].* = head_magic.*;
    head[9] = 1;
    try appendPage(&list, flag_first_page, 0, &.{head_bytes}, &head);
    const comment: [255]u8 = @splat('c');
    try appendPage(&list, 0, 0, &.{255}, &comment);
    try appendPage(&list, 0, 0, &.{1}, "c");
    try appendPage(&list, flag_last_page, 960, &.{1}, "a");
    const ogg = try parse(list.items);
    var cursor = ogg.start();
    var scratch: [packet_bytes_max]u8 = undefined;
    try testing.expectEqualStrings("a", ogg.nextPacket(&cursor, &scratch).?);
}

test "a pre-skip past the end of the audio leaves no frames" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try appendHeaders(&list, 1, 1);
    try appendPage(&list, flag_last_page, 100, &.{1}, "a");
    try testing.expectEqual(0, (try parse(list.items)).length_frames);
}

test "a file with no audio pages is rejected" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try appendHeaders(&list, 1, 1);
    try testing.expectError(error.InvalidFile, parse(list.items));
}

test "a flipped bit is rejected, and a cut file is rejected or plays what it still has" {
    const flipped = try testing.allocator.dupe(u8, test_tone);
    defer testing.allocator.free(flipped);
    flipped[flipped.len / 2] ^= 1;
    try testing.expectError(error.InvalidFile, parse(flipped));
    for (0..test_tone.len - 1) |len| {
        const ogg = parse(test_tone[0..len]) catch continue;
        try testing.expect(ogg.length_frames < test_tone_frames);
    }
}

test "a later format version and surround are refused" {
    var later: std.ArrayList(u8) = .empty;
    defer later.deinit(testing.allocator);
    try appendHeaders(&later, 2, 0x10);
    try testing.expectError(error.Unsupported, parse(later.items));
    var surround: std.ArrayList(u8) = .empty;
    defer surround.deinit(testing.allocator);
    try appendHeaders(&surround, 6, 1);
    try testing.expectError(error.Unsupported, parse(surround.items));
}
