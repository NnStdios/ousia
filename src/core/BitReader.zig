//! Bit-level reader for netcode and packed formats, the inverse of
//! `BitWriter`: bits are consumed LSB-first within each byte and
//! little-endian across bytes. Failed reads rewind to where they started,
//! so the reader state is always defined. No allocator: the caller owns
//! the input and any output buffers.

const std = @import("std");

/// Reads bits from a caller-owned buffer.
pub const BitReader = @This();

/// Failure modes: running out of input, a bit count above 64, a malformed
/// varint, a string above `max_string_len`, or a caller buffer too small.
pub const Error = error{ EndOfStream, InvalidBitCount, InvalidVarint, StringTooLong, BufferTooSmall };

/// Longest string `readString` accepts; matches `BitWriter.max_string_len`.
pub const max_string_len: usize = 65535;

buf: []const u8,
bit_pos: usize = 0,

/// Starts a reader over the bytes a `BitWriter` produced.
pub fn init(buf: []const u8) BitReader {
    return .{ .buf = buf };
}

/// Bits left to read.
pub fn remainingBits(r: *const BitReader) usize {
    return r.buf.len * 8 - r.bit_pos;
}

/// Reads `bits` into the low bits of a `u64`. Zero bits is a no-op
/// returning 0; more than 64 is an error.
pub fn readBits(r: *BitReader, bits: u8) Error!u64 {
    if (bits > 64) return error.InvalidBitCount;
    if (bits == 0) return 0;
    if (bits > r.remainingBits()) return error.EndOfStream;

    var out: u64 = 0;
    var shift: u8 = 0;
    var remaining: u8 = bits;
    while (remaining > 0) {
        const byte = r.buf[r.bit_pos / 8];
        const bit_i: u3 = @intCast(r.bit_pos % 8);
        const take: u8 = @min(remaining, 8 - @as(u8, bit_i));
        const mask: u8 = @truncate((@as(u16, 1) << @as(u4, @intCast(take))) - 1);
        const chunk: u8 = (byte >> bit_i) & mask;
        out |= @as(u64, chunk) << @as(u6, @intCast(shift));
        shift += take;
        r.bit_pos += take;
        remaining -= take;
    }
    return out;
}

/// Reads one bit as a bool.
pub fn readBool(r: *BitReader) Error!bool {
    return (try r.readBits(1)) == 1;
}

/// Reads `out.len` bytes at the current (possibly unaligned) position.
pub fn readBytes(r: *BitReader, out: []u8) Error!void {
    if (out.len > r.buf.len) return error.EndOfStream;
    if (out.len * 8 > r.remainingBits()) return error.EndOfStream;
    if (r.bit_pos % 8 == 0) {
        @memcpy(out, r.buf[r.bit_pos / 8 ..][0..out.len]);
        r.bit_pos += out.len * 8;
    } else {
        for (out) |*b| b.* = @intCast(try r.readBits(8));
    }
}

/// Reads a length-prefixed string into `out` and returns it. The length is
/// validated against `max_string_len`, `out.len`, and the remaining input
/// before any bytes are copied.
pub fn readString(r: *BitReader, out: []u8) Error![]const u8 {
    const start = r.bit_pos;
    const len = r.readVarint() catch |e| {
        r.bit_pos = start;
        return e;
    };
    if (len > max_string_len) return r.rewindFail(start, error.StringTooLong);
    if (len > out.len) return r.rewindFail(start, error.BufferTooSmall);
    if (len * 8 > r.remainingBits()) return r.rewindFail(start, error.EndOfStream);

    const dst = out[0..@intCast(len)];
    try r.readBytes(dst);
    return dst;
}

/// Reads an unsigned LEB128 varint (at most 10 bytes). Overlong encodings
/// - a final zero group after more than one byte - and groups that
/// overflow 64 bits are rejected.
pub fn readVarint(r: *BitReader) Error!u64 {
    const start = r.bit_pos;
    var result: u64 = 0;
    var shift: u8 = 0;
    var count: usize = 0;
    while (true) {
        const byte: u8 = @intCast(r.readBits(8) catch |e| {
            r.bit_pos = start;
            return e;
        });
        count += 1;
        const group: u64 = byte & 0x7F;
        if (shift == 63 and group > 1) return r.rewindFail(start, error.InvalidVarint);
        result |= group << @as(u6, @intCast(shift));
        if (byte & 0x80 == 0) {
            if (count > 1 and group == 0) return r.rewindFail(start, error.InvalidVarint);
            return result;
        }
        shift += 7;
        if (count == 10) return r.rewindFail(start, error.InvalidVarint);
    }
}

/// Reconstructs a `f32` from a `bits`-wide step over `[min, max]`, the
/// inverse of `BitWriter.quantizeF32`: error is at most half a step, both
/// endpoints return exactly, and out-of-range steps clamp. Like the
/// writer, internals run in f64 so huge finite ranges stay exact. The
/// range comes from our code, not the wire; pass the same finite range
/// the writer used - a NaN range yields NaN.
pub fn dequantizeF32(q: u64, min: f32, max: f32, bits: u8) Error!f32 {
    if (bits > 32) return error.InvalidBitCount;
    if (bits == 0 or min == max) return min;
    const steps: u64 = (@as(u64, 1) << @as(u6, @intCast(bits))) - 1;
    const clamped = @min(q, steps);
    if (clamped == steps) return max;
    const min64: f64 = min;
    const span = @as(f64, max) - min64;
    const t = @as(f64, @floatFromInt(clamped)) / @as(f64, @floatFromInt(steps));
    return @floatCast(min64 + t * span);
}

/// Reads `bits` quantized over `[min, max]`; the stream-level inverse of
/// `BitWriter.writeQuantizedF32`. Validates `bits` before consuming
/// anything, so a failed call leaves the reader untouched.
pub fn readQuantizedF32(r: *BitReader, min: f32, max: f32, bits: u8) Error!f32 {
    if (bits > 32) return error.InvalidBitCount;
    const q = try r.readBits(bits);
    return dequantizeF32(q, min, max, bits);
}

fn rewindFail(r: *BitReader, start: usize, e: Error) Error {
    r.bit_pos = start;
    return e;
}

test "BitReader truncation leaves state defined" {
    var r = BitReader.init(&.{0xAB});
    try std.testing.expectError(error.EndOfStream, r.readBits(16));
    try std.testing.expectEqual(@as(u64, 0xAB), try r.readBits(8));
    try std.testing.expectEqual(@as(usize, 0), r.remainingBits());
}

test "BitReader rejects hostile bit counts" {
    var r = BitReader.init(&.{ 0xFF, 0xFF });
    try std.testing.expectError(error.InvalidBitCount, r.readBits(65));
    try std.testing.expectError(error.InvalidBitCount, r.readBits(200));
    try std.testing.expectEqual(@as(usize, 16), r.remainingBits());
}

test "BitReader reads 0, 32, and 64 bits" {
    var buf: [8]u8 = .{ 0xBE, 0xBA, 0xFE, 0xCA, 0xEF, 0xBE, 0xAD, 0xDE };
    var r = BitReader.init(&buf);
    try std.testing.expectEqual(@as(u64, 0), try r.readBits(0));
    try std.testing.expectEqual(@as(u64, 0xDEADBEEFCAFEBABE), try r.readBits(64));
    try std.testing.expectEqual(@as(usize, 0), r.remainingBits());

    var buf2: [4]u8 = .{ 0x78, 0x56, 0x34, 0x12 };
    var r2 = BitReader.init(&buf2);
    try std.testing.expectEqual(@as(u64, 0x12345678), try r2.readBits(32));
}

test "BitReader varint round trips the boundary values" {
    var buf: [16]u8 = undefined;
    const BitWriter = @import("BitWriter.zig").BitWriter;
    for ([_]u64{ 0, 127, 128, 300, std.math.maxInt(u64) }) |v| {
        var w = BitWriter.init(&buf);
        try w.writeVarint(v);
        var r = BitReader.init(w.written());
        try std.testing.expectEqual(v, try r.readVarint());
    }
}

test "BitReader rejects malformed varints and rewinds" {
    var a = BitReader.init(&.{ 0x80, 0x00 });
    try std.testing.expectError(error.InvalidVarint, a.readVarint());
    var b = BitReader.init(&.{ 0x80, 0x80, 0x00 });
    try std.testing.expectError(error.InvalidVarint, b.readVarint());
    var c = BitReader.init(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02 });
    try std.testing.expectError(error.InvalidVarint, c.readVarint());
    var d = BitReader.init(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01 });
    try std.testing.expectError(error.InvalidVarint, d.readVarint());

    var r = BitReader.init(&.{ 0x80, 0x00 });
    try std.testing.expectError(error.InvalidVarint, r.readVarint());
    try std.testing.expectEqual(@as(u64, 0x80), try r.readBits(8));
}

test "BitReader truncated varint rewinds" {
    var r = BitReader.init(&.{0x80});
    try std.testing.expectError(error.EndOfStream, r.readVarint());
    try std.testing.expectEqual(@as(u64, 0x80), try r.readBits(8));
}

test "BitReader string validates length before copying" {
    const BitWriter = @import("BitWriter.zig").BitWriter;
    var buf: [16]u8 = undefined;
    var w = BitWriter.init(&buf);
    try w.writeString("ousia");
    var r = BitReader.init(w.written());

    var out: [8]u8 = undefined;
    const s = try r.readString(&out);
    try std.testing.expectEqualSlices(u8, "ousia", s);

    var w2 = BitWriter.init(&buf);
    try w2.writeVarint(8);
    try w2.writeBytes("AB");
    var r2 = BitReader.init(w2.written());
    var out2: [8]u8 = undefined;
    try std.testing.expectError(error.EndOfStream, r2.readString(&out2));
    try std.testing.expectEqual(@as(u64, 8), try r2.readVarint());

    var w3 = BitWriter.init(&buf);
    try w3.writeVarint(max_string_len + 1);
    var r3 = BitReader.init(w3.written());
    var out3: [8]u8 = undefined;
    try std.testing.expectError(error.StringTooLong, r3.readString(&out3));

    var w4 = BitWriter.init(&buf);
    try w4.writeString("abcd");
    var r4 = BitReader.init(w4.written());
    var out4: [2]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, r4.readString(&out4));
}

test "BitReader dequantization error bound via the stream" {
    const BitWriter = @import("BitWriter.zig").BitWriter;
    const half_step = 2.0 / 255.0 / 2.0;
    var buf: [16]u8 = undefined;
    for ([_]f32{ -1.0, -0.5, 0.0, 0.3, 0.7, 1.0 }) |v| {
        var w = BitWriter.init(&buf);
        try w.writeQuantizedF32(v, -1.0, 1.0, 8);
        var r = BitReader.init(w.written());
        try std.testing.expectApproxEqAbs(v, try r.readQuantizedF32(-1.0, 1.0, 8), half_step + 1e-6);
    }
    try std.testing.expectEqual(@as(f32, -1.0), try BitReader.dequantizeF32(0, -1.0, 1.0, 8));
    try std.testing.expectEqual(@as(f32, 1.0), try BitReader.dequantizeF32(255, -1.0, 1.0, 8));
    try std.testing.expectEqual(@as(f32, 1.0), try BitReader.dequantizeF32(9999, -1.0, 1.0, 8));
    try std.testing.expectEqual(@as(f32, 3.0), try BitReader.dequantizeF32(7, 3.0, 3.0, 8));
    try std.testing.expectEqual(@as(f32, 3.0), try BitReader.dequantizeF32(7, 3.0, 4.0, 0));
    try std.testing.expectError(error.InvalidBitCount, BitReader.dequantizeF32(0, 0, 1, 33));
    try std.testing.expectError(error.InvalidBitCount, BitReader.dequantizeF32(0, 0, 1, 64));
}

test "BitReader stream quantization endpoints at wide bit counts" {
    const BitWriter = @import("BitWriter.zig").BitWriter;
    var buf: [64]u8 = undefined;
    for ([_]u8{ 8, 25, 31, 32 }) |bits| {
        var w_max = BitWriter.init(&buf);
        try w_max.writeQuantizedF32(7.0, 0.0, 7.0, bits);
        var r_max = BitReader.init(w_max.written());
        try std.testing.expectEqual(@as(f32, 7.0), try r_max.readQuantizedF32(0.0, 7.0, bits));

        var w_min = BitWriter.init(&buf);
        try w_min.writeQuantizedF32(0.0, 0.0, 7.0, bits);
        var r_min = BitReader.init(w_min.written());
        try std.testing.expectEqual(@as(f32, 0.0), try r_min.readQuantizedF32(0.0, 7.0, bits));
    }
}

test "BitReader stream quantization huge and invalid ranges" {
    const BitWriter = @import("BitWriter.zig").BitWriter;
    var buf: [64]u8 = undefined;
    const lo = -std.math.floatMax(f32);
    const hi = std.math.floatMax(f32);

    var w = BitWriter.init(&buf);
    try w.writeQuantizedF32(hi, lo, hi, 32);
    var r = BitReader.init(w.written());
    try std.testing.expectEqual(hi, try r.readQuantizedF32(lo, hi, 32));

    var w_mid = BitWriter.init(&buf);
    try w_mid.writeQuantizedF32(0.0, lo, hi, 32);
    var r_mid = BitReader.init(w_mid.written());
    // Midpoint rounds to step 2^31, decoding ~7.9e28 above zero: inside
    // the 1e29 tolerance, but barely - the margin is intentional.
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), try r_mid.readQuantizedF32(lo, hi, 32), 1e29);

    try std.testing.expectError(error.InvalidValue, BitWriter.quantizeF32(0.0, -std.math.inf(f32), std.math.inf(f32), 8));
    try std.testing.expectError(error.InvalidValue, BitWriter.quantizeF32(0.0, -std.math.inf(f32), 0.0, 8));
    try std.testing.expectError(error.InvalidValue, BitWriter.quantizeF32(0.0, 0.0, std.math.inf(f32), 8));
}

test "BitWriter to BitReader random-width round trip" {
    const BitWriter = @import("BitWriter.zig").BitWriter;
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rand = prng.random();

    var bits_list: [256]u8 = undefined;
    var vals: [256]u64 = undefined;
    var buf: [2048]u8 = undefined;
    var w = BitWriter.init(&buf);
    for (0..256) |i| {
        bits_list[i] = rand.uintLessThan(u8, 65);
        const mask: u64 = if (bits_list[i] == 0) 0 else ~@as(u64, 0) >> @as(u6, @intCast(64 - bits_list[i]));
        vals[i] = rand.int(u64) & mask;
        try w.writeBits(vals[i], bits_list[i]);
    }

    var r = BitReader.init(w.written());
    for (0..256) |i| {
        try std.testing.expectEqual(vals[i], try r.readBits(bits_list[i]));
    }
    // Only byte-alignment padding bits remain.
    try std.testing.expect(r.remainingBits() < 8);
}

test "BitReader readQuantizedF32 validates bits before consuming" {
    const BitWriter = @import("BitWriter.zig").BitWriter;
    var buf: [8]u8 = undefined;
    var w = BitWriter.init(&buf);
    try w.writeBits(0xFFFF, 16);
    var r = BitReader.init(w.written());
    const before = r.remainingBits();
    try std.testing.expectError(error.InvalidBitCount, r.readQuantizedF32(0.0, 1.0, 40));
    try std.testing.expectEqual(before, r.remainingBits());
}

test "BitReader bools round trip" {
    const BitWriter = @import("BitWriter.zig").BitWriter;
    var buf: [2]u8 = undefined;
    var w = BitWriter.init(&buf);
    try w.writeBool(true);
    try w.writeBool(false);
    try w.writeBool(true);
    var r = BitReader.init(w.written());
    try std.testing.expectEqual(true, try r.readBool());
    try std.testing.expectEqual(false, try r.readBool());
    try std.testing.expectEqual(true, try r.readBool());
}
