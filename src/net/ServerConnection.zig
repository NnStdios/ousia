const std = @import("std");
const Transport = @import("Transport.zig");
const Connection = @import("Connection.zig");
const ConnectToken = @import("ConnectToken.zig");
const Listener = @import("Listener.zig");
const handshake = @import("handshake.zig");
const Timestamp = std.Io.Timestamp;

/// One client's connection on the server, from the token `Listener`
/// accepted. Its first reliable message is the welcome. The client sends its
/// token with every packet until it hears back; those resends belong here,
/// while a different token from the same address means the client started
/// over. Free with `deinit`. Not thread-safe.
pub const ServerConnection = @This();

connection: Connection,
token_id: ConnectToken.Id,

/// Starts the connection `accepted` describes and queues `welcome`,
/// the game's own bytes, as its first reliable message. Pass the
/// datagram the listener accepted to `receive` next.
pub fn init(
    gpa: std.mem.Allocator,
    transport: Transport,
    accepted: Listener.Accepted,
    now: Timestamp,
    welcome: []const u8,
    params: Connection.Params,
) error{ OutOfMemory, MessageTooLarge }!ServerConnection {
    var connection: Connection = try .init(gpa, transport, accepted.address, accepted.keys, .server, now, params);
    errdefer connection.deinit();
    try connection.enqueue(welcome);
    return .{ .connection = connection, .token_id = accepted.token_id };
}

pub fn deinit(server_connection: *ServerConnection) void {
    server_connection.connection.deinit();
}

/// Whether a datagram from this connection's address belongs to it. False
/// for a connect request, and for another token than this connection's,
/// which means the client started over: give those to the `Listener`, and
/// replace this connection if it accepts one.
pub fn owns(server_connection: *const ServerConnection, datagram: []const u8) bool {
    return switch (handshake.kindOf(datagram) orelse return true) {
        .sealed_with_token => datagram.len > 1 + handshake.token_overhead and
            std.mem.eql(u8, &server_connection.token_id, datagram[1..][0..@sizeOf(ConnectToken.Id)]),
        .connect_request => false,
        else => true,
    };
}

/// Takes in a datagram this connection `owns`; see `Connection.receive`.
pub fn receive(server_connection: *ServerConnection, now: Timestamp, datagram: []const u8) error{OutOfMemory}!?Connection.Received {
    const sealed = Connection.sealedPart(datagram) orelse return null;
    return server_connection.connection.receive(now, sealed);
}
