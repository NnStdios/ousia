const std = @import("std");
const Transport = @import("Transport.zig");
const LoopbackTransport = @import("LoopbackTransport.zig");
const LossyTransport = @import("LossyTransport.zig");
const Channel = @import("Channel.zig");
const Timestamp = std.Io.Timestamp;

/// Two channels joined over loopback, each side sending through its own
/// lossy wrapper, for tests. Initialised in place, since the channels point
/// into it. Free with `deinit`.
pub const TestLink = @This();

network: LoopbackTransport,
ends: [2]*LoopbackTransport.Endpoint,
lossy: [2]LossyTransport,
channels: [2]Channel,
buffer: [Transport.max_packet_size]u8 = undefined,

/// Side 1 sends with `options.seed + 1`, so the two directions differ.
pub fn init(link: *TestLink, gpa: std.mem.Allocator, options: LossyTransport.Options) !void {
    link.network = .init(gpa);
    errdefer link.network.deinit();
    for (&link.ends) |*end| end.* = try link.network.open();
    for (&link.lossy, link.ends, 0..) |*lossy, end, side| {
        var side_options = options;
        side_options.seed +%= side;
        lossy.* = try .init(gpa, end.transport(), side_options);
    }
    link.channels = @splat(.empty);
}

pub fn deinit(link: *TestLink) void {
    for (&link.lossy) |*lossy| lossy.deinit();
    link.network.deinit();
}

/// Moves both directions' time to `now`, delivering what is due.
pub fn advance(link: *TestLink, now: Timestamp) void {
    for (&link.lossy) |*lossy| lossy.update(now);
}

/// Sends `payload` from side `side`'s channel to the other side and returns
/// the packet's sequence.
pub fn send(link: *TestLink, side: usize, now: Timestamp, payload: []const u8) !u16 {
    var packet_buffer: [Channel.max_packet_size]u8 = undefined;
    const packet = try link.channels[side].write(now, payload, &packet_buffer);
    try link.lossy[side].transport().send(link.ends[1 - side].address, packet.bytes);
    return packet.sequence;
}

/// Hands each packet waiting for side `side` to its channel, and each one the
/// channel accepts to `on_receive`.
pub fn deliver(
    link: *TestLink,
    now: Timestamp,
    side: usize,
    context: anytype,
    on_receive: fn (@TypeOf(context), Channel.Received) anyerror!void,
) !void {
    while (try link.ends[side].transport().receive(&link.buffer)) |datagram| {
        if (link.channels[side].receive(now, datagram.data)) |received| try on_receive(context, received);
    }
}

/// `milliseconds` after time zero.
pub fn atMilliseconds(milliseconds: i64) Timestamp {
    return .fromNanoseconds(@as(i96, milliseconds) * std.time.ns_per_ms);
}
