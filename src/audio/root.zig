//! Sound. Keeps miniaudio and libopus to itself. A game uses `Audio`; the rest
//! is for spatializers.

/// Plays sounds from the VFS without ever blocking the caller.
pub const Audio = @import("Audio.zig");

/// A lower-latency way out for finished sound, wired in by the client.
pub const NativeOutput = @import("NativeOutput.zig");

/// What places sounds in the world, and what it is told of them.
pub const Spatializer = @import("Spatializer.zig");
pub const VoiceEffect = @import("VoiceEffect.zig");
pub const Emitter = @import("Emitter.zig");
pub const Listener = @import("Listener.zig");

/// Ways round walls for a `Spatializer` to send sound along.
pub const Routes = @import("Routes.zig");
pub const CornerGraph = @import("CornerGraph.zig");
pub const TriangleTree = @import("TriangleTree.zig");
pub const Door = @import("Door.zig");

/// Mixes sounds. Games go through `Audio`; a spatializer's tests mix with this.
pub const Mixer = @import("Mixer.zig");

test {
    _ = @import("Audio.zig");
    _ = @import("BusNode.zig");
    _ = @import("Compressor.zig");
    _ = @import("CornerGraph.zig");
    _ = @import("Door.zig");
    _ = @import("Ducker.zig");
    _ = @import("Listener.zig");
    _ = @import("Limiter.zig");
    _ = @import("Mixer.zig");
    _ = @import("OggOpus.zig");
    _ = @import("OpusReader.zig");
    _ = @import("PcmReader.zig");
    _ = @import("Routes.zig");
    _ = @import("Sound.zig");
    _ = @import("TriangleTree.zig");
}
