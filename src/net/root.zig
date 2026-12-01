//! Networking for any game: transports, channels, and encrypted connections.
//! What a game sends over them is its own.

/// The datagram interface the protocol sends and receives through.
pub const Transport = @import("Transport.zig");

/// A non-blocking UDP socket over IPv4 or IPv6, usable as a `Transport`.
pub const Socket = @import("Socket.zig");

/// Turns what a player types into a server's address.
pub const server_address = @import("server_address.zig");

/// An in-process network of `Transport` endpoints, for a local server.
pub const LoopbackTransport = @import("LoopbackTransport.zig");

/// A wrapper that loses, duplicates, delays, and reorders a transport's
/// packets, for tests.
pub const LossyTransport = @import("LossyTransport.zig");

/// Sequence numbers that wrap, and a ring buffer keyed by them.
pub const sequence = @import("sequence.zig");

/// A smoothed round-trip time estimate.
pub const RoundTripTime = @import("RoundTripTime.zig");

/// An unreliable packet stream with one peer: sequences, acks, and the round trip.
pub const Channel = @import("Channel.zig");

/// Reliable, ordered messages carried inside channel packets.
pub const ReliableQueue = @import("ReliableQueue.zig");

/// Encrypted, authenticated packets with replay protection, for one connection.
pub const PacketCrypto = @import("PacketCrypto.zig");

/// Agreeing on a connection's packet keys with X25519.
pub const key_exchange = @import("key_exchange.zig");

/// The server's sealed, address-bound offer of a connection.
pub const ConnectToken = @import("ConnectToken.zig");

/// The connect tokens a server has accepted, so each opens one connection.
pub const UsedTokens = @import("UsedTokens.zig");

/// The wire formats of connecting and of sealed packets.
pub const handshake = @import("handshake.zig");

/// An open, encrypted connection with one peer, shared by client and server.
pub const Connection = @import("Connection.zig");

/// The server's front door: answers connect requests and accepts tokens.
pub const Listener = @import("Listener.zig");

/// One client's connection on the server.
pub const ServerConnection = @import("ServerConnection.zig");

/// Connecting to a server and staying connected.
pub const ClientConnection = @import("ClientConnection.zig");

/// The cvars that tune connections, and the params read from them.
pub const net_cvars = @import("net_cvars.zig");

/// The engine's and the game's protocol versions, which both sides must share.
pub const ProtocolVersion = @import("ProtocolVersion.zig").ProtocolVersion;

/// The version of this layer's wire formats; bump it on any change. A game
/// versions its own beside it; see `ProtocolVersion`.
pub const protocol_version: u16 = 1;

test {
    _ = @import("Transport.zig");
    _ = @import("Socket.zig");
    _ = @import("server_address.zig");
    _ = @import("LoopbackTransport.zig");
    _ = @import("LossyTransport.zig");
    _ = @import("sequence.zig");
    _ = @import("RoundTripTime.zig");
    _ = @import("Channel.zig");
    _ = @import("ReliableQueue.zig");
    _ = @import("PacketCrypto.zig");
    _ = @import("key_exchange.zig");
    _ = @import("ConnectToken.zig");
    _ = @import("UsedTokens.zig");
    _ = @import("handshake.zig");
    _ = @import("Connection.zig");
    _ = @import("Listener.zig");
    _ = @import("ServerConnection.zig");
    _ = @import("ClientConnection.zig");
    _ = @import("net_cvars.zig");
}
