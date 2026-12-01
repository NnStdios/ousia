//! Turns what a player types into a server's address.

const std = @import("std");
const Address = @import("Transport.zig").Address;
const HostName = std.Io.net.HostName;

/// The UDP port servers listen on unless told otherwise, and the one an
/// address without a port means.
pub const default_port: u16 = 27015;

pub const ResolveError = error{ InvalidAddress, UnknownHost };

/// Reads `127.0.0.1`, `::1`, `[::1]`, or `play.example.org`, each with
/// `:port` after it if wanted, except a bare IPv6 address, which needs the
/// brackets for that. Blocks while a name is looked up.
pub fn resolve(io: std.Io, text: []const u8) ResolveError!Address {
    return literal(text) orelse lookUp(io, text);
}

fn literal(text: []const u8) ?Address {
    // `parseLiteral` only takes IPv6 in brackets.
    if (Address.parseIp6(text, default_port)) |address| return address else |_| {}
    var address = Address.parseLiteral(text) catch return null;
    if (address.getPort() == 0) address.setPort(default_port);
    return address;
}

fn lookUp(io: std.Io, text: []const u8) ResolveError!Address {
    const colon = std.mem.findScalarLast(u8, text, ':');
    const port = if (colon) |i| std.fmt.parseInt(u16, text[i + 1 ..], 10) catch return error.InvalidAddress else default_port;
    const host = HostName.init(text[0 .. colon orelse text.len]) catch return error.InvalidAddress;
    // At this capacity `lookup` never waits on the queue; the first address found is used.
    var results: [16]HostName.LookupResult = undefined;
    var queue: std.Io.Queue(HostName.LookupResult) = .init(&results);
    var canonical_name: [HostName.max_len]u8 = undefined;
    host.lookup(io, &queue, .{ .port = port, .canonical_name_buffer = &canonical_name }) catch return error.UnknownHost;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |address| return address,
        .canonical_name => {},
    } else |_| return error.UnknownHost;
}

const testing = std.testing;

fn expectResolves(text: []const u8, expected: []const u8, port: u16) !void {
    const address = try resolve(testing.io, text);
    try testing.expect(address.eql(&try Address.parse(expected, port)));
}

test "addresses read with and without a port, over IPv4 and IPv6" {
    try expectResolves("127.0.0.1", "127.0.0.1", default_port);
    try expectResolves("127.0.0.1:27016", "127.0.0.1", 27016);
    try expectResolves("::1", "::1", default_port);
    try expectResolves("[::1]", "::1", default_port);
    try expectResolves("[::1]:27016", "::1", 27016);
}

test "a host name resolves, with or without a port" {
    const address = resolve(testing.io, "localhost:27016") catch |err| switch (err) {
        // A machine that cannot resolve its own name says nothing about this code.
        error.UnknownHost => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectEqual(27016, address.getPort());
    try testing.expectEqual(default_port, (try resolve(testing.io, "localhost")).getPort());
}

test "a bad address is refused" {
    for ([_][]const u8{ "", "127.0.0.1:port", "127.0.0.1:99999", "bad host", "[::1", "[::1]:x" }) |text| {
        try testing.expectError(error.InvalidAddress, resolve(testing.io, text));
    }
}
