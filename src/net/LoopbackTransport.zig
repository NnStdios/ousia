const std = @import("std");
const Transport = @import("Transport.zig");
const Address = Transport.Address;

/// An in-process network, as for a singleplayer game's local server: each
/// endpoint has an address, and a datagram sent to it waits in its queue
/// until it receives it. Delivery is instant, in order, and lossless until a
/// queue is full. Free with `deinit`, which frees every endpoint. Not
/// thread-safe.
pub const LoopbackTransport = @This();

gpa: std.mem.Allocator,
endpoints: std.ArrayList(*Endpoint) = .empty,

/// Datagrams an endpoint holds before newer ones are dropped, as a full
/// socket receive buffer drops them.
pub const queue_capacity = 256;

/// One address on the network, with its queue of waiting datagrams.
pub const Endpoint = struct {
    network: *LoopbackTransport,
    address: Address,
    queue: [queue_capacity]Packet = undefined,
    /// Index in `queue` of the oldest waiting datagram.
    head: usize = 0,
    count: usize = 0,

    const Packet = struct {
        from: Address,
        len: usize,
        bytes: [Transport.max_packet_size]u8,
    };

    /// This endpoint as a `Transport`; valid until the network's `deinit`.
    pub fn transport(endpoint: *Endpoint) Transport {
        return .{ .ptr = endpoint, .vtable = &vtable };
    }

    fn push(endpoint: *Endpoint, from: Address, data: []const u8) void {
        if (endpoint.count == queue_capacity) return;
        const packet = &endpoint.queue[(endpoint.head + endpoint.count) % queue_capacity];
        packet.from = from;
        packet.len = data.len;
        @memcpy(packet.bytes[0..data.len], data);
        endpoint.count += 1;
    }

    fn pop(endpoint: *Endpoint, buffer: []u8) ?Transport.Datagram {
        if (endpoint.count == 0) return null;
        const packet = &endpoint.queue[endpoint.head];
        endpoint.head = (endpoint.head + 1) % queue_capacity;
        endpoint.count -= 1;
        @memcpy(buffer[0..packet.len], packet.bytes[0..packet.len]);
        return .{ .from = packet.from, .data = buffer[0..packet.len] };
    }
};

pub fn init(gpa: std.mem.Allocator) LoopbackTransport {
    return .{ .gpa = gpa };
}

pub fn deinit(network: *LoopbackTransport) void {
    for (network.endpoints.items) |endpoint| network.gpa.destroy(endpoint);
    network.endpoints.deinit(network.gpa);
}

/// Adds an endpoint with a new address on 127.0.0.1 (ports from 1 up);
/// owned by the network. The network must not move while endpoints are in use.
pub fn open(network: *LoopbackTransport) error{ OutOfMemory, TooManyEndpoints }!*Endpoint {
    const port = std.math.cast(u16, network.endpoints.items.len + 1) orelse return error.TooManyEndpoints;
    try network.endpoints.ensureUnusedCapacity(network.gpa, 1);
    const endpoint = try network.gpa.create(Endpoint);
    endpoint.* = .{ .network = network, .address = .{ .ip4 = .loopback(port) } };
    network.endpoints.appendAssumeCapacity(endpoint);
    return endpoint;
}

fn find(network: *LoopbackTransport, address: Address) ?*Endpoint {
    for (network.endpoints.items) |endpoint| {
        if (endpoint.address.eql(&address)) return endpoint;
    }
    return null;
}

const vtable: Transport.VTable = .{ .send = send, .receive = receive };

fn send(ptr: *anyopaque, to: Address, data: []const u8) Transport.SendError!void {
    const endpoint: *Endpoint = @ptrCast(@alignCast(ptr));
    const destination = endpoint.network.find(to) orelse return;
    destination.push(endpoint.address, data);
}

fn receive(ptr: *anyopaque, buffer: []u8) Transport.ReceiveError!?Transport.Datagram {
    const endpoint: *Endpoint = @ptrCast(@alignCast(ptr));
    return endpoint.pop(buffer);
}

const testing = std.testing;

test "loopback endpoints exchange datagrams in order, from the sender's address" {
    var network: LoopbackTransport = .init(testing.allocator);
    defer network.deinit();
    const client = try network.open();
    const server = try network.open();
    var buffer: [Transport.max_packet_size]u8 = undefined;

    try testing.expectEqual(null, try server.transport().receive(&buffer));
    try client.transport().send(server.address, "one");
    try client.transport().send(server.address, "two");

    const one = (try server.transport().receive(&buffer)).?;
    try testing.expectEqualStrings("one", one.data);
    try testing.expect(one.from.eql(&client.address));
    try testing.expectEqualStrings("two", (try server.transport().receive(&buffer)).?.data);
    try testing.expectEqual(null, try server.transport().receive(&buffer));

    try server.transport().send(one.from, "reply");
    try testing.expectEqualStrings("reply", (try client.transport().receive(&buffer)).?.data);
}

test "a loopback datagram to an unknown address is lost, and one too large is refused" {
    var network: LoopbackTransport = .init(testing.allocator);
    defer network.deinit();
    const endpoint = try network.open();
    var buffer: [Transport.max_packet_size]u8 = undefined;

    try endpoint.transport().send(.{ .ip4 = .loopback(9999) }, "lost");
    const oversized: [Transport.max_packet_size + 1]u8 = @splat(0);
    try testing.expectError(error.PacketTooLarge, endpoint.transport().send(endpoint.address, &oversized));
    const largest: [Transport.max_packet_size]u8 = @splat(3);
    try endpoint.transport().send(endpoint.address, &largest);
    try testing.expectEqualSlices(u8, &largest, (try endpoint.transport().receive(&buffer)).?.data);
    try testing.expectEqual(null, try endpoint.transport().receive(&buffer));
}

test "a full loopback queue drops new datagrams and keeps the waiting ones, across the ring's wrap" {
    var network: LoopbackTransport = .init(testing.allocator);
    defer network.deinit();
    const sender = try network.open();
    const receiver = try network.open();
    var buffer: [Transport.max_packet_size]u8 = undefined;

    for (0..10) |_| {
        try sender.transport().send(receiver.address, "x");
        _ = (try receiver.transport().receive(&buffer)).?;
    }
    for (0..queue_capacity + 5) |i| {
        try sender.transport().send(receiver.address, std.mem.asBytes(&@as(u32, @intCast(i))));
    }
    for (0..queue_capacity) |i| {
        const datagram = (try receiver.transport().receive(&buffer)).?;
        try testing.expectEqual(@as(u32, @intCast(i)), std.mem.bytesToValue(u32, datagram.data));
    }
    try testing.expectEqual(null, try receiver.transport().receive(&buffer));
}
