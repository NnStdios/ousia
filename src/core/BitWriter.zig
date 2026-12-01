//! Bit-level writer for netcode and packed formats. Bits are packed
//! LSB-first within each byte and little-endian across bytes - a fixed
//! on-wire order, never host-endian. Failed writes leave the writer where
//! it was. No allocator: the caller owns the buffer, and `init` zeroes it.

const std = @import("std");

/// Writes bits into a caller-owned buffer.
pub const BitWriter = @This();

/// Failure modes: buffer too small, a bit count above 64, a value with set
/// bits outside its bit count, a non-finite or out-of-order quantization
/// range, or a string above `max_string_len`.
pub const Error = error{ Overflow, InvalidBitCount, InvalidValue, StringTooLong };

/// Longest string `writeString` accepts; matches `BitReader.max_string_len`.
pub const max_string_len: usize = 65535;

buf: []u8,
bit_pos: usize = 0,

/// Starts a writer over `buf`, clearing it. The memset is the price of the
/// OR-writes; packets pay it once per buffer.
pub fn init(buf: []u8) BitWriter {
    @memset(buf, 0);
    return .{ .buf = buf };
}

/// Bits written so far.
pub fn bitsWritten(w: *const BitWriter) usize {
    return w.bit_pos;
}

/// The bytes written so far; hand this to `BitReader.init`.
pub fn written(w: *const BitWriter) []const u8 {
    return w.buf[0 .. (w.bit_pos + 7) / 8];
}

/// Drops everything written after bit `bit_pos`, clearing those bits so the
/// OR-writes that follow land on zeroes. `bit_pos` must not be past the end.
pub fn rewind(w: *BitWriter, bit_pos: usize) void {
    std.debug.assert(bit_pos <= w.bit_pos);
    const first_byte = bit_pos / 8;
    if (bit_pos % 8 != 0) {
        const keep: u8 = (@as(u8, 1) << @intCast(bit_pos % 8)) - 1;
        w.buf[first_byte] &= keep;
        @memset(w.buf[first_byte + 1 .. (w.bit_pos + 7) / 8], 0);
    } else {
        @memset(w.buf[first_byte .. (w.bit_pos + 7) / 8], 0);
    }
    w.bit_pos = bit_pos;
}

/// Writes the low `bits` of `value`. Zero bits is a no-op; more than 64
/// bits, or a value with set bits outside `bits`, is an error - never a
/// silent mask.
pub fn writeBits(w: *BitWriter, value: u64, bits: u8) Error!void {
    if (bits > 64) return error.InvalidBitCount;
    if (bits == 0) return;
    if (bits < 64 and value >> @as(u6, @intCast(bits)) != 0) return error.InvalidValue;
    if (w.bit_pos + bits > w.buf.len * 8) return error.Overflow;

    var v = value;
    var remaining: u8 = bits;
    while (remaining > 0) {
        const bit_i: u3 = @intCast(w.bit_pos % 8);
        const take: u8 = @min(remaining, 8 - @as(u8, bit_i));
        const mask: u64 = (@as(u64, 1) << @as(u6, @intCast(take))) - 1;
        w.buf[w.bit_pos / 8] |= @intCast((v & mask) << bit_i);
        v >>= @as(u6, @intCast(take));
        w.bit_pos += take;
        remaining -= take;
    }
}

/// Writes `b` as one bit.
pub fn writeBool(w: *BitWriter, b: bool) Error!void {
    try w.writeBits(@intFromBool(b), 1);
}

/// Writes `bytes` at the current (possibly unaligned) bit position.
pub fn writeBytes(w: *BitWriter, bytes: []const u8) Error!void {
    if (bytes.len > w.buf.len) return error.Overflow;
    if (w.bit_pos + bytes.len * 8 > w.buf.len * 8) return error.Overflow;
    if (w.bit_pos % 8 == 0) {
        @memcpy(w.buf[w.bit_pos / 8 ..][0..bytes.len], bytes);
        w.bit_pos += bytes.len * 8;
    } else {
        for (bytes) |b| try w.writeBits(b, 8);
    }
}

/// Writes `s` as a varint length prefix followed by the bytes, checked
/// against the buffer capacity before anything is written.
pub fn writeString(w: *BitWriter, s: []const u8) Error!void {
    if (s.len > max_string_len) return error.StringTooLong;
    const needed = (varintByteLen(s.len) + s.len) * 8;
    if (w.bit_pos + needed > w.buf.len * 8) return error.Overflow;
    try w.writeVarint(s.len);
    try w.writeBytes(s);
}

/// Writes `value` as an unsigned LEB128 varint (at most 10 bytes), with
/// the space for all of it checked before any byte is written.
pub fn writeVarint(w: *BitWriter, value: u64) Error!void {
    if (w.bit_pos + varintByteLen(value) * 8 > w.buf.len * 8) return error.Overflow;
    var v = value;
    while (true) {
        var byte: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) byte |= 0x80;
        try w.writeBits(byte, 8);
        if (v == 0) return;
    }
}

/// Writes `v` quantized over `[min, max]` into `bits` (at most 32).
pub fn writeQuantizedF32(w: *BitWriter, v: f32, min: f32, max: f32, bits: u8) Error!void {
    try w.writeBits(try quantizeF32(v, min, max, bits), bits);
}

/// Quantizes `v` over `[min, max]` into a `bits`-wide integer (the value
/// `writeQuantizedF32` serializes). Out-of-range values clamp; NaN, a
/// non-finite or empty-ordered range, or more than 32 bits are errors.
/// Internals run in f64: f32 cannot resolve steps above ~24 bits, and the
/// f64 span keeps huge finite ranges exact.
pub fn quantizeF32(v: f32, min: f32, max: f32, bits: u8) Error!u64 {
    if (bits > 32) return error.InvalidBitCount;
    if (std.math.isNan(v) or std.math.isNan(min) or std.math.isNan(max)) return error.InvalidValue;
    if (!std.math.isFinite(min) or !std.math.isFinite(max)) return error.InvalidValue;
    if (max < min) return error.InvalidValue;
    if (bits == 0 or min == max) return 0;
    const steps: u64 = (@as(u64, 1) << @as(u6, @intCast(bits))) - 1;
    const min64: f64 = min;
    const max64: f64 = max;
    const span = max64 - min64;
    const t = (@as(f64, std.math.clamp(v, min, max)) - min64) / span;
    const q: u64 = @intFromFloat(@round(t * @as(f64, @floatFromInt(steps))));
    return @min(q, steps);
}

fn varintByteLen(value: u64) usize {
    var len: usize = 1;
    var v = value;
    while (v >= 0x80) : (v >>= 7) len += 1;
    return len;
}

test "BitWriter packs LSB-first" {
    var buf: [4]u8 = undefined;
    var w = BitWriter.init(&buf);
    try w.writeBits(0b10110, 5);
    try w.writeBits(1, 1);
    try w.writeBits(0b111, 3);
    try std.testing.expectEqualSlices(u8, &.{ 0xF6, 0x01 }, w.written());
}

test "BitWriter writes 32 and 64 bits little-endian" {
    var buf: [16]u8 = undefined;
    var w = BitWriter.init(&buf);
    try w.writeBits(0xDEADBEEFCAFEBABE, 64);
    try std.testing.expectEqualSlices(u8, &.{ 0xBE, 0xBA, 0xFE, 0xCA, 0xEF, 0xBE, 0xAD, 0xDE }, w.written());

    var w2 = BitWriter.init(&buf);
    try w2.writeBits(0x12345678, 32);
    try std.testing.expectEqualSlices(u8, &.{ 0x78, 0x56, 0x34, 0x12 }, w2.written());
}

test "BitWriter zero bits is a no-op" {
    var buf: [2]u8 = undefined;
    var w = BitWriter.init(&buf);
    try w.writeBits(0xFF, 0);
    try std.testing.expectEqual(@as(usize, 0), w.bitsWritten());
    try std.testing.expectEqual(@as(usize, 0), w.written().len);
}

test "BitWriter rejects hostile bit counts and overflow" {
    var buf: [2]u8 = undefined;
    var w = BitWriter.init(&buf);
    try std.testing.expectError(error.InvalidBitCount, w.writeBits(1, 65));
    try std.testing.expectError(error.Overflow, w.writeBits(1, 17));
    try std.testing.expectEqual(@as(usize, 0), w.bitsWritten());

    var big: [max_string_len + 1]u8 = undefined;
    var w2 = BitWriter.init(&big);
    try std.testing.expectError(error.StringTooLong, w2.writeString(&big));
}

test "BitWriter rejects values wider than their bit count" {
    var buf: [8]u8 = undefined;
    var w = BitWriter.init(&buf);
    try w.writeBits(0xFF, 8);
    try std.testing.expectError(error.InvalidValue, w.writeBits(0x1FF, 8));
    try std.testing.expectError(error.InvalidValue, w.writeBits(@as(u64, 1) << 32, 32));
    try std.testing.expectEqual(@as(usize, 8), w.bitsWritten());

    var w2 = BitWriter.init(&buf);
    try w2.writeBits(std.math.maxInt(u64), 64);
    try std.testing.expectEqual(@as(usize, 64), w2.bitsWritten());
}

test "BitWriter varint overflow leaves nothing written" {
    var buf: [2]u8 = undefined;
    var w = BitWriter.init(&buf);
    try w.writeBits(0xAB, 8);
    try std.testing.expectError(error.Overflow, w.writeVarint(300));
    try std.testing.expectEqual(@as(usize, 8), w.bitsWritten());
    try std.testing.expectEqual(@as(u8, 0), w.buf[1]);
}

test "BitWriter varint layout is LEB128" {
    var buf: [16]u8 = undefined;

    var w0 = BitWriter.init(&buf);
    try w0.writeVarint(0);
    try std.testing.expectEqualSlices(u8, &.{0x00}, w0.written());

    var w1 = BitWriter.init(&buf);
    try w1.writeVarint(127);
    try std.testing.expectEqualSlices(u8, &.{0x7F}, w1.written());

    var w2 = BitWriter.init(&buf);
    try w2.writeVarint(128);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x01 }, w2.written());

    var w3 = BitWriter.init(&buf);
    try w3.writeVarint(300);
    try std.testing.expectEqualSlices(u8, &.{ 0xAC, 0x02 }, w3.written());

    var w4 = BitWriter.init(&buf);
    try w4.writeVarint(std.math.maxInt(u64));
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01 },
        w4.written(),
    );
}

test "BitWriter bytes after odd bit counts stay unaligned" {
    var buf: [8]u8 = undefined;
    var w = BitWriter.init(&buf);
    try w.writeBits(0b101, 3);
    try w.writeBytes("AB");
    try std.testing.expectEqual(@as(usize, 19), w.bitsWritten());

    var r = @import("BitReader.zig").BitReader.init(w.written());
    try std.testing.expectEqual(@as(u64, 0b101), try r.readBits(3));
    var out: [2]u8 = undefined;
    try r.readBytes(&out);
    try std.testing.expectEqualSlices(u8, "AB", &out);
}

test "BitWriter quantization endpoints, clamping, and errors" {
    try std.testing.expectEqual(@as(u64, 0), try BitWriter.quantizeF32(-1.0, -1.0, 1.0, 8));
    try std.testing.expectEqual(@as(u64, 255), try BitWriter.quantizeF32(1.0, -1.0, 1.0, 8));
    try std.testing.expectEqual(@as(u64, 0), try BitWriter.quantizeF32(-2.0, -1.0, 1.0, 8));
    try std.testing.expectEqual(@as(u64, 255), try BitWriter.quantizeF32(2.0, -1.0, 1.0, 8));
    try std.testing.expectEqual(@as(u64, 255), try BitWriter.quantizeF32(std.math.inf(f32), -1.0, 1.0, 8));
    try std.testing.expectEqual(@as(u64, 0), try BitWriter.quantizeF32(-std.math.inf(f32), -1.0, 1.0, 8));
    try std.testing.expectEqual(@as(u64, 0), try BitWriter.quantizeF32(5.0, 5.0, 5.0, 8));
    try std.testing.expectEqual(@as(u64, 0), try BitWriter.quantizeF32(5.0, 0.0, 1.0, 0));

    try std.testing.expectError(error.InvalidValue, BitWriter.quantizeF32(std.math.nan(f32), 0, 1, 8));
    try std.testing.expectError(error.InvalidValue, BitWriter.quantizeF32(0, std.math.nan(f32), 1, 8));
    try std.testing.expectError(error.InvalidValue, BitWriter.quantizeF32(0, 1, 0, 8));
    try std.testing.expectError(error.InvalidBitCount, BitWriter.quantizeF32(0, 0, 1, 33));
}

test "BitWriter rewind clears what came after, mid-byte too" {
    var buf: [4]u8 = undefined;
    var w = BitWriter.init(&buf);
    try w.writeBits(0b101, 3);
    const mark = w.bitsWritten();
    try w.writeBits(0x1FFFF, 17);
    w.rewind(mark);
    try w.writeBits(0b10, 2);
    try std.testing.expectEqualSlices(u8, &.{0b10101}, w.written());
    try std.testing.expectEqual(@as(u8, 0), buf[1]);
    try std.testing.expectEqual(@as(u8, 0), buf[2]);

    w.rewind(0);
    try std.testing.expectEqual(@as(usize, 0), w.written().len);
    try std.testing.expectEqual(@as(u8, 0), buf[0]);
}
