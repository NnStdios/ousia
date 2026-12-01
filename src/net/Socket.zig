const std = @import("std");
const Transport = @import("Transport.zig");
const Address = Transport.Address;
const log = @import("core").log;

/// A non-blocking UDP socket over IPv4 or IPv6; close with `close`. Not
/// thread-safe.
pub const Socket = @This();

io: std.Io,
socket: std.Io.net.Socket,

/// Waiting no time makes the std's send and receive try once without
/// blocking.
const no_wait: std.Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };

pub const OpenError = std.Io.net.IpAddress.BindError;

/// Binds a UDP socket to `local`; port 0 picks a free port (read it back
/// with `address`). An IPv6 socket also serves IPv4 peers, so a server bound
/// to `[::]` reaches both.
pub fn open(io: std.Io, local: Address) OpenError!Socket {
    const socket = try local.bind(io, .{
        .mode = .dgram,
        .protocol = .udp,
        .ip6_only = if (local == .ip6) false else null,
    });
    return .{ .io = io, .socket = socket };
}

pub fn close(socket: *Socket) void {
    socket.socket.close(socket.io);
}

/// The bound address, with the port the system picked for port 0.
pub fn address(socket: *const Socket) Address {
    return socket.socket.address;
}

/// This socket as a `Transport`; valid while the socket is open and does not move.
pub fn transport(socket: *Socket) Transport {
    return .{ .ptr = socket, .vtable = &vtable };
}

const vtable: Transport.VTable = .{ .send = send, .receive = receive };

fn send(ptr: *anyopaque, to: Address, data: []const u8) Transport.SendError!void {
    const socket: *Socket = @ptrCast(@alignCast(ptr));
    socket.socket.sendTimeout(socket.io, &to, data, no_wait) catch |err| return switch (err) {
        error.Timeout,
        error.SystemResources,
        error.ConcurrencyUnavailable,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.NetworkDown,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.AccessDenied,
        => error.PacketDropped,
        error.MessageOversize => error.PacketTooLarge,
        error.AddressFamilyUnsupported => error.AddressFamilyUnsupported,
        error.Canceled => error.Canceled,
        error.FastOpenAlreadyInProgress, error.SocketUnconnected, error.Unexpected => unexpected("send", err),
    };
}

fn receive(ptr: *anyopaque, buffer: []u8) Transport.ReceiveError!?Transport.Datagram {
    const socket: *Socket = @ptrCast(@alignCast(ptr));
    while (true) {
        const message = socket.socket.receiveTimeout(socket.io, buffer, no_wait) catch |err| switch (err) {
            error.Timeout => return null,
            // Reports of earlier sends that never arrived, and datagrams too big for the buffer: skip them.
            error.PortUnreachable, error.ConnectionResetByPeer, error.ConnectionTimedOut, error.MessageOversize => continue,
            error.SystemResources,
            error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded,
            error.ConcurrencyUnavailable,
            => return error.SystemResources,
            error.NetworkDown => return error.NetworkDown,
            error.Canceled => return error.Canceled,
            error.SocketUnconnected, error.Unexpected => return unexpected("receive", err),
        };
        if (message.flags.trunc or message.data.len > Transport.max_packet_size) continue;
        return .{ .from = plainAddress(message.from), .data = message.data };
    }
}

/// `from` with an IPv4-mapped IPv6 address turned into plain IPv4, so a peer
/// has the same address whether an IPv4 or a dual-stack socket heard it.
fn plainAddress(from: Address) Address {
    return switch (from) {
        .ip4 => from,
        .ip6 => |ip6| if (std.Io.net.Ip4Address.fromIp6(ip6)) |ip4| .{ .ip4 = ip4 } else from,
    };
}

fn unexpected(operation: []const u8, err: anyerror) error{Unexpected} {
    log.err(.net, "UDP {s} failed: {}", .{ operation, err });
    return error.Unexpected;
}

const testing = std.testing;

/// Waits up to a second for a datagram to reach `socket`, as the loopback
/// interface delivers it on its own schedule.
fn receiveSoon(socket: *Socket, buffer: []u8) !Transport.Datagram {
    for (0..1000) |_| {
        if (try socket.transport().receive(buffer)) |datagram| return datagram;
        try std.Io.sleep(socket.io, .fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

fn openOrSkip(address_to_bind: Address) !Socket {
    return Socket.open(testing.io, address_to_bind) catch |err| switch (err) {
        // A machine without IPv6 skips the IPv6 tests.
        error.AddressUnavailable, error.AddressFamilyUnsupported => error.SkipZigTest,
        else => err,
    };
}

fn expectRoundTrip(local: Address) !void {
    var a = try openOrSkip(local);
    defer a.close();
    var b = try openOrSkip(local);
    defer b.close();
    var buffer: [Transport.max_packet_size]u8 = undefined;

    try testing.expectEqual(null, try b.transport().receive(&buffer));
    try a.transport().send(b.address(), "ping");
    const ping = try receiveSoon(&b, &buffer);
    try testing.expectEqualStrings("ping", ping.data);
    try testing.expect(ping.from.eql(&a.address()));

    try b.transport().send(ping.from, "pong");
    try testing.expectEqualStrings("pong", (try receiveSoon(&a, &buffer)).data);
}

test "UDP datagrams travel both ways over IPv4 loopback, and an empty socket returns null" {
    try expectRoundTrip(.{ .ip4 = .loopback(0) });
}

test "UDP datagrams travel both ways over IPv6 loopback" {
    try expectRoundTrip(.{ .ip6 = .loopback(0) });
}

test "a dual-stack socket hears an IPv4 peer at its plain IPv4 address and answers it" {
    var server = try openOrSkip(.{ .ip6 = .unspecified(0) });
    defer server.close();
    var client = try Socket.open(testing.io, .{ .ip4 = .loopback(0) });
    defer client.close();
    var buffer: [Transport.max_packet_size]u8 = undefined;

    try client.transport().send(.{ .ip4 = .loopback(server.address().getPort()) }, "hello");
    const hello = try receiveSoon(&server, &buffer);
    try testing.expect(hello.from.eql(&client.address()));
    try server.transport().send(hello.from, "welcome");
    try testing.expectEqualStrings("welcome", (try receiveSoon(&client, &buffer)).data);
}

test "datagrams over max_packet_size are dropped and the next one is received" {
    var receiver = try Socket.open(testing.io, .{ .ip4 = .loopback(0) });
    defer receiver.close();
    var sender = try Socket.open(testing.io, .{ .ip4 = .loopback(0) });
    defer sender.close();
    var buffer: [Transport.max_packet_size]u8 = undefined;

    const oversized: [Transport.max_packet_size + 1]u8 = @splat(7);
    try testing.expectError(error.PacketTooLarge, sender.transport().send(receiver.address(), &oversized));
    // The raw std socket sends past the transport's limit, as a peer with other rules could.
    try sender.socket.send(testing.io, &receiver.address(), &oversized);
    try sender.transport().send(receiver.address(), "after");
    try testing.expectEqualStrings("after", (try receiveSoon(&receiver, &buffer)).data);
}

test "a datagram sent to a closed port is lost without failing later receives" {
    var socket = try Socket.open(testing.io, .{ .ip4 = .loopback(0) });
    defer socket.close();
    var closed = try Socket.open(testing.io, .{ .ip4 = .loopback(0) });
    const closed_address = closed.address();
    closed.close();
    var buffer: [Transport.max_packet_size]u8 = undefined;

    try socket.transport().send(closed_address, "nobody home");
    try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    try testing.expectEqual(null, try socket.transport().receive(&buffer));
}
