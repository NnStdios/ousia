//! Agreeing on a connection's packet keys over the open network, with X25519.
//! The client sends a fresh public key, the server answers with its identity
//! key and a fresh key of its own, and each side derives the same `Keys`.
//! Someone watching the packets learns nothing about the keys, and since both
//! fresh keys are thrown away after the handshake, recorded traffic stays
//! unreadable even if the server's identity key leaks later. Only the holder
//! of the identity key can derive the keys, so a client that knows the right
//! identity key also knows it talks to the real server.

const std = @import("std");
const ProtocolVersion = @import("ProtocolVersion.zig").ProtocolVersion;
const PacketCrypto = @import("PacketCrypto.zig");
const X25519 = std.crypto.dh.X25519;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
const Keys = PacketCrypto.Keys;

/// An X25519 key pair: a server's long-lived identity, or one side's fresh
/// key for a single handshake.
pub const KeyPair = X25519.KeyPair;

/// Bytes in a public key on the wire.
pub const public_key_size = X25519.public_length;

/// An X25519 public key as sent on the wire.
pub const PublicKey = [public_key_size]u8;

/// A short form of a public key for people to compare: the first 8 bytes of
/// its SHA-256, as lowercase hex.
pub const Fingerprint = [16]u8;

/// The fingerprint shown when a server's identity key is not the expected one.
pub fn fingerprint(public_key: PublicKey) Fingerprint {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&public_key, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8], .lower);
}

pub const Error = error{
    /// The peer sent a public key that would make the shared secret
    /// predictable; a real peer never does.
    WeakPublicKey,
};

/// The server's answer to a client's public key.
pub const ServerReply = struct {
    /// Sent to the client with the server's identity public key.
    ephemeral_public_key: PublicKey,
    keys: Keys,
};

/// Server side: derives the connection's keys from the client's fresh public
/// key, using a fresh key pair of its own that is forgotten on return.
pub fn reply(io: std.Io, identity: KeyPair, client_public_key: PublicKey, version: ProtocolVersion) Error!ServerReply {
    var ephemeral: KeyPair = .generate(io);
    defer std.crypto.secureZero(u8, &ephemeral.secret_key);
    return .{
        .ephemeral_public_key = ephemeral.public_key,
        .keys = derive(
            try sharedSecret(ephemeral.secret_key, client_public_key),
            try sharedSecret(identity.secret_key, client_public_key),
            client_public_key,
            identity.public_key,
            ephemeral.public_key,
            version,
        ),
    };
}

/// Client side: derives the same keys from the server's two public keys.
/// Forget `client` afterwards; it is for one handshake only.
pub fn finish(
    client: KeyPair,
    server_identity_public_key: PublicKey,
    server_ephemeral_public_key: PublicKey,
    version: ProtocolVersion,
) Error!Keys {
    return derive(
        try sharedSecret(client.secret_key, server_ephemeral_public_key),
        try sharedSecret(client.secret_key, server_identity_public_key),
        client.public_key,
        server_identity_public_key,
        server_ephemeral_public_key,
        version,
    );
}

fn sharedSecret(secret_key: [X25519.secret_length]u8, public_key: PublicKey) Error![X25519.shared_length]u8 {
    return X25519.scalarmult(secret_key, public_key) catch error.WeakPublicKey;
}

/// Mixes both secrets with every public key and the protocol version, so the
/// keys differ whenever any of them does.
fn derive(
    ephemeral_secret: [X25519.shared_length]u8,
    identity_secret: [X25519.shared_length]u8,
    client_public_key: PublicKey,
    server_identity_public_key: PublicKey,
    server_ephemeral_public_key: PublicKey,
    version: ProtocolVersion,
) Keys {
    var salt: [12]u8 = undefined;
    salt[0..8].* = "ousiakey".*;
    std.mem.writeInt(u32, salt[8..12], version.toInt(), .little);
    var secret_material = ephemeral_secret ++ identity_secret;
    defer std.crypto.secureZero(u8, &secret_material);
    var pseudorandom_key = Hkdf.extract(&salt, &secret_material);
    defer std.crypto.secureZero(u8, &pseudorandom_key);

    const transcript = client_public_key ++ server_identity_public_key ++ server_ephemeral_public_key;
    var key_bytes: [Keys.size]u8 = undefined;
    Hkdf.expand(&key_bytes, &transcript, pseudorandom_key);
    return .{
        .client_to_server = key_bytes[0..PacketCrypto.key_size].*,
        .server_to_client = key_bytes[PacketCrypto.key_size..].*,
    };
}

const testing = std.testing;
const test_version: ProtocolVersion = .{ .game = 3 };

test "client and server derive the same keys, and fresh keys differ every handshake" {
    const identity: KeyPair = .generate(testing.io);
    const client: KeyPair = .generate(testing.io);
    const server = try reply(testing.io, identity, client.public_key, test_version);
    const keys = try finish(client, identity.public_key, server.ephemeral_public_key, test_version);
    try testing.expectEqual(server.keys, keys);
    try testing.expect(!std.mem.eql(u8, &keys.client_to_server, &keys.server_to_client));

    const again = try reply(testing.io, identity, client.public_key, test_version);
    try testing.expect(!std.mem.eql(u8, &server.keys.client_to_server, &again.keys.client_to_server));
}

test "a client told the wrong identity key derives different keys" {
    const identity: KeyPair = .generate(testing.io);
    const impostor: KeyPair = .generate(testing.io);
    const client: KeyPair = .generate(testing.io);
    const server = try reply(testing.io, identity, client.public_key, test_version);
    const keys = try finish(client, impostor.public_key, server.ephemeral_public_key, test_version);
    try testing.expect(!std.mem.eql(u8, &server.keys.client_to_server, &keys.client_to_server));
}

test "a client on another game version derives different keys" {
    const identity: KeyPair = .generate(testing.io);
    const client: KeyPair = .generate(testing.io);
    const server = try reply(testing.io, identity, client.public_key, test_version);
    const keys = try finish(client, identity.public_key, server.ephemeral_public_key, .{ .game = test_version.game + 1 });
    try testing.expect(!std.mem.eql(u8, &server.keys.client_to_server, &keys.client_to_server));
}

test "a weak public key is refused" {
    const identity: KeyPair = .generate(testing.io);
    const zero: PublicKey = @splat(0);
    try testing.expectError(error.WeakPublicKey, reply(testing.io, identity, zero, test_version));
    const client: KeyPair = .generate(testing.io);
    try testing.expectError(error.WeakPublicKey, finish(client, identity.public_key, zero, test_version));
}

test "a fingerprint is the first 8 bytes of the key's SHA-256 in lowercase hex, so it stays the same across versions" {
    const zero: PublicKey = @splat(0);
    try testing.expectEqualStrings("66687aadf862bd77", &fingerprint(zero));
}
