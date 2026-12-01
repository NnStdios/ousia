const net = @import("root.zig");

/// What a client and a server must agree on to talk: the version of the
/// engine's wire formats and the game's own version of what it sends over
/// them. The handshake refuses a mismatch, and packet keys are bound to it.
pub const ProtocolVersion = packed struct(u32) {
    engine: u16 = net.protocol_version,
    /// The game's; bump it on any change to what the game sends.
    game: u16,

    pub fn toInt(version: ProtocolVersion) u32 {
        return @bitCast(version);
    }

    pub fn fromInt(integer: u32) ProtocolVersion {
        return @bitCast(integer);
    }
};
