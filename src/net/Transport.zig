//! The datagram interface the protocol sends and receives through:
//! unreliable, unordered packets, as UDP gives them. A `Socket` carries them
//! over the network and a `LoopbackTransport` within one process.

const std = @import("std");

/// A type-erased datagram endpoint; copy it freely, it does not own the
/// endpoint behind it.
pub const Transport = @This();

ptr: *anyopaque,
vtable: *const VTable,

/// Where a datagram comes from or goes to.
pub const Address = std.Io.net.IpAddress;

/// Largest datagram a transport sends or receives, bytes. It fits the
/// 1280-byte minimum IPv6 MTU with room for IP and UDP headers, so packets
/// are never fragmented on the way.
pub const max_packet_size = 1200;

pub const SendError = error{
    /// The data is longer than `max_packet_size`.
    PacketTooLarge,
    /// The packet was lost before it left: no route, the network is down, or
    /// the send buffer is full. The protocol recovers as from any UDP loss.
    PacketDropped,
    /// An IPv6 address sent from an IPv4 socket.
    AddressFamilyUnsupported,
    Canceled,
    Unexpected,
};

pub const ReceiveError = error{
    NetworkDown,
    /// The operating system ran out of memory or file descriptors.
    SystemResources,
    Canceled,
    Unexpected,
};

/// A received datagram.
pub const Datagram = struct {
    from: Address,
    /// Points into the buffer passed to `receive`.
    data: []u8,
};

/// The functions an endpoint implements; see `send` and `receive`.
pub const VTable = struct {
    send: *const fn (ptr: *anyopaque, to: Address, data: []const u8) SendError!void,
    receive: *const fn (ptr: *anyopaque, buffer: []u8) ReceiveError!?Datagram,
};

/// Sends `data` as one datagram to `to`, without blocking. A datagram sent
/// to an address nobody listens on is lost, not an error.
pub fn send(transport: Transport, to: Address, data: []const u8) SendError!void {
    if (data.len > max_packet_size) return error.PacketTooLarge;
    return transport.vtable.send(transport.ptr, to, data);
}

/// The next waiting datagram, copied into `buffer`, or null when none is
/// waiting; never blocks. `buffer` holds at least `max_packet_size` bytes.
/// Datagrams longer than `max_packet_size` are dropped.
pub fn receive(transport: Transport, buffer: []u8) ReceiveError!?Datagram {
    std.debug.assert(buffer.len >= max_packet_size);
    return transport.vtable.receive(transport.ptr, buffer);
}
