const std = @import("std");
const net = @import("root.zig");
const Aead = std.crypto.aead.aegis.Aegis128L;

/// Encrypts and authenticates one connection's packets in both directions,
/// and refuses replays. Each packet carries a 64-bit counter that is never
/// reused, so a packet replayed at any later time is refused, however far
/// the channel's 16-bit sequences have wrapped since. `net.protocol_version`
/// is authenticated with every packet, so a peer on another version cannot
/// open them. Allocates nothing. Not thread-safe.
pub const PacketCrypto = @This();

send_key: Key,
receive_key: Key,
next_send_counter: u64 = 0,
/// Highest counter opened so far.
highest_received: u64 = 0,
/// Bit `i` is set when counter `highest_received - i` has been opened.
received_bits: u256 = 0,

/// Bytes a sealed packet adds to its plaintext: the counter and the tag.
pub const overhead: usize = counter_size + Aead.tag_length;

/// Packets accepted this far behind the newest one opened; older ones are
/// refused as replays. Matches `Channel.window`, which drops them anyway.
pub const replay_window = 256;

pub const key_size: usize = Aead.key_length;
pub const Key = [key_size]u8;

/// One connection's two packet keys, one per direction.
pub const Keys = struct {
    client_to_server: Key,
    server_to_client: Key,

    pub const size = 2 * key_size;
};

/// Which end of the connection this is, to pick the key for each direction.
pub const Side = enum { client, server };

pub const OpenError = error{
    /// Shorter than `overhead`.
    Truncated,
    /// Already opened, or older than `replay_window`.
    Replayed,
    /// Tampered with, sealed with another key, or by another protocol version.
    Forged,
};

const counter_size = 8;

comptime {
    std.debug.assert(replay_window == @bitSizeOf(@TypeOf(@as(PacketCrypto, undefined).received_bits)));
}

pub fn init(keys: Keys, side: Side) PacketCrypto {
    return switch (side) {
        .client => .{ .send_key = keys.client_to_server, .receive_key = keys.server_to_client },
        .server => .{ .send_key = keys.server_to_client, .receive_key = keys.client_to_server },
    };
}

/// Seals `plaintext` into `out` and returns the sealed packet, a prefix of
/// `out`. `out` holds at least `plaintext.len + overhead` bytes.
pub fn seal(crypto: *PacketCrypto, plaintext: []const u8, out: []u8) []u8 {
    return crypto.sealVersioned(net.protocol_version, plaintext, out);
}

/// Opens a sealed packet into `out` and returns the plaintext, a prefix of
/// `out`. `out` holds at least `packet.len - overhead` bytes. A packet that
/// fails changes nothing, so forged packets cannot push real ones out of the
/// replay window.
pub fn open(crypto: *PacketCrypto, packet: []const u8, out: []u8) OpenError![]u8 {
    return crypto.openVersioned(net.protocol_version, packet, out);
}

fn sealVersioned(crypto: *PacketCrypto, version: u32, plaintext: []const u8, out: []u8) []u8 {
    std.debug.assert(out.len >= plaintext.len + overhead);
    std.debug.assert(crypto.next_send_counter != std.math.maxInt(u64));
    const counter = crypto.next_send_counter;
    crypto.next_send_counter += 1;

    std.mem.writeInt(u64, out[0..counter_size], counter, .little);
    const ciphertext = out[counter_size..][0..plaintext.len];
    const tag = out[counter_size + plaintext.len ..][0..Aead.tag_length];
    Aead.encrypt(ciphertext, tag, plaintext, &associatedData(version), nonce(counter), crypto.send_key);
    return out[0 .. plaintext.len + overhead];
}

fn openVersioned(crypto: *PacketCrypto, version: u32, packet: []const u8, out: []u8) OpenError![]u8 {
    if (packet.len < overhead) return error.Truncated;
    const counter = std.mem.readInt(u64, packet[0..counter_size], .little);
    if (crypto.wasReceived(counter)) return error.Replayed;

    const ciphertext = packet[counter_size .. packet.len - Aead.tag_length];
    const tag = packet[packet.len - Aead.tag_length ..][0..Aead.tag_length].*;
    std.debug.assert(out.len >= ciphertext.len);
    const plaintext = out[0..ciphertext.len];
    Aead.decrypt(plaintext, ciphertext, tag, &associatedData(version), nonce(counter), crypto.receive_key) catch
        return error.Forged;
    crypto.markReceived(counter);
    return plaintext;
}

/// Also true for counters too far behind to remember.
fn wasReceived(crypto: *const PacketCrypto, counter: u64) bool {
    if (counter > crypto.highest_received) return false;
    const behind = crypto.highest_received - counter;
    if (behind >= replay_window) return true;
    return crypto.received_bits & (@as(u256, 1) << @intCast(behind)) != 0;
}

fn markReceived(crypto: *PacketCrypto, counter: u64) void {
    if (counter > crypto.highest_received) {
        const ahead = counter - crypto.highest_received;
        crypto.received_bits = if (ahead >= replay_window) 0 else crypto.received_bits << @intCast(ahead);
        crypto.highest_received = counter;
    }
    crypto.received_bits |= @as(u256, 1) << @intCast(crypto.highest_received - counter);
}

fn associatedData(version: u32) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, version, .little);
    return bytes;
}

fn nonce(counter: u64) [Aead.nonce_length]u8 {
    var bytes: [Aead.nonce_length]u8 = @splat(0);
    std.mem.writeInt(u64, bytes[0..counter_size], counter, .little);
    return bytes;
}

const testing = std.testing;

const test_keys: Keys = .{
    .client_to_server = @splat(0x11),
    .server_to_client = @splat(0x22),
};

const TestPair = struct {
    client: PacketCrypto = .init(test_keys, .client),
    server: PacketCrypto = .init(test_keys, .server),
    sealed: [64 + overhead]u8 = undefined,
    opened: [64]u8 = undefined,

    fn sealFromClient(pair: *TestPair, plaintext: []const u8) []u8 {
        return pair.client.seal(plaintext, &pair.sealed);
    }
};

test "packets open in both directions, and a key only opens its own direction" {
    var pair: TestPair = .{};
    const to_server = pair.sealFromClient("hello server");
    try testing.expectEqualStrings("hello server", try pair.server.open(to_server, &pair.opened));

    var to_client_buffer: [64 + overhead]u8 = undefined;
    const to_client = pair.server.seal("hello client", &to_client_buffer);
    try testing.expectEqualStrings("hello client", try pair.client.open(to_client, &pair.opened));

    var echo: PacketCrypto = .init(test_keys, .client);
    try testing.expectError(error.Forged, echo.open(pair.client.seal("loop", &pair.sealed), &pair.opened));
}

test "a change to any byte, or a cut, makes a packet fail to open" {
    var pair: TestPair = .{};
    const sealed = pair.sealFromClient("snapshot bytes");
    for (0..sealed.len) |i| {
        sealed[i] ^= 0x01;
        try testing.expectError(error.Forged, pair.server.open(sealed, &pair.opened));
        sealed[i] ^= 0x01;
    }
    try testing.expectError(error.Forged, pair.server.open(sealed[0 .. sealed.len - 1], &pair.opened));
    try testing.expectError(error.Truncated, pair.server.open(sealed[0 .. overhead - 1], &pair.opened));
    try testing.expectEqualStrings("snapshot bytes", try pair.server.open(sealed, &pair.opened));
}

test "an empty packet still authenticates" {
    var pair: TestPair = .{};
    const sealed = pair.sealFromClient("");
    try testing.expectEqual(overhead, sealed.len);
    try testing.expectEqual(0, (try pair.server.open(sealed, &pair.opened)).len);
    try testing.expectError(error.Replayed, pair.server.open(sealed, &pair.opened));
}

test "a packet sealed under another protocol version fails to open" {
    var pair: TestPair = .{};
    const sealed = pair.client.sealVersioned(net.protocol_version + 1, "from the future", &pair.sealed);
    try testing.expectError(error.Forged, pair.server.open(sealed, &pair.opened));
}

test "replays are refused, late packets inside the window open once, and older ones are refused" {
    var pair: TestPair = .{};
    var packets: [replay_window + 2][8 + overhead]u8 = undefined;
    for (&packets, 0..) |*packet, i| {
        var plaintext: [8]u8 = undefined;
        std.mem.writeInt(u64, &plaintext, i, .little);
        _ = pair.client.seal(&plaintext, packet);
    }
    var opened: [8]u8 = undefined;

    _ = try pair.server.open(&packets[replay_window + 1], &opened);
    try testing.expectError(error.Replayed, pair.server.open(&packets[replay_window + 1], &opened));

    _ = try pair.server.open(&packets[2], &opened);
    try testing.expectEqual(2, std.mem.readInt(u64, &opened, .little));
    try testing.expectError(error.Replayed, pair.server.open(&packets[2], &opened));

    try testing.expectError(error.Replayed, pair.server.open(&packets[1], &opened));
    try testing.expectError(error.Replayed, pair.server.open(&packets[0], &opened));

    for (packets[3 .. replay_window + 1]) |*packet| _ = try pair.server.open(packet, &opened);
    for (&packets) |*packet| try testing.expectError(error.Replayed, pair.server.open(packet, &opened));
}

test "a forged packet with a far-ahead counter does not move the replay window" {
    var pair: TestPair = .{};
    const first = pair.sealFromClient("first");
    var first_copy: [5 + overhead]u8 = undefined;
    @memcpy(&first_copy, first);

    var forged = first_copy;
    std.mem.writeInt(u64, forged[0..8], 1_000_000, .little);
    try testing.expectError(error.Forged, pair.server.open(&forged, &pair.opened));
    try testing.expectEqualStrings("first", try pair.server.open(&first_copy, &pair.opened));
}

test "a jump of more than a window forgets everything older" {
    var pair: TestPair = .{};
    var early: [overhead]u8 = undefined;
    _ = pair.client.seal("", &early);
    pair.client.next_send_counter = 5000;
    var late: [overhead]u8 = undefined;
    _ = pair.client.seal("", &late);

    _ = try pair.server.open(&late, &pair.opened);
    try testing.expectError(error.Replayed, pair.server.open(&early, &pair.opened));
    try testing.expectEqual(1, @popCount(pair.server.received_bits));
}
