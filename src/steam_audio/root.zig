//! Sound placed with Steam Audio: HRTF, walls that muffle, and rooms that ring.
//! Optional: a game that leaves this layer out pans with `audio`'s own panner.

/// Pass its `createSpatializer` to `audio.Audio.useSpatializer`.
pub const SteamAudio = @import("SteamAudio.zig");

test {
    _ = @import("SteamAudio.zig");
    _ = @import("SteamAudioSimulation.zig");
    _ = @import("mixer_tests.zig");
}
