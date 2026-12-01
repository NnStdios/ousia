//! Where a sound plays from, and how far it carries.

const std = @import("std");
const core = @import("core");

const Vec3 = core.math.Vec3;

/// Plain data, in world metres.
pub const Emitter = @This();

/// How a sound fades between `distance_min` and `distance_max`.
pub const Falloff = enum(u8) {
    /// Straight down, reaching silence at `distance_max`.
    linear,
    /// Falls quickly at first, then slowly, roughly halving as distance doubles.
    inverse,
    /// `(distance / distance_min) ^ -rolloff`, for a steeper or gentler curve than `inverse`.
    exponential,
};

/// The defaults carry about as far as a normal sound in CS 1.6.
pub const Attenuation = struct {
    falloff: Falloff = .linear,
    /// Full volume within this distance, metres.
    distance_min: f32 = 1,
    /// The fade stops here, metres: silence only with `linear`, as the others hold what is left.
    distance_max: f32 = 32,
    /// How steep the fade is; 1 is natural, higher fades faster.
    rolloff: f32 = 1,
};

position: Vec3,
attenuation: Attenuation = .{},
/// Metres from the sound at which it starts to centre in the head, so walking
/// through it has no flip; 0 keeps it fully placed. The default is less than
/// `player_width`, so a player beside you stays exactly placed.
centre_radius: f32 = 0.5,

/// How much of its volume this sound keeps at `distance` metres, 0 to 1.
pub fn gainAt(emitter: Emitter, distance: f32) f32 {
    const attenuation = emitter.attenuation;
    const clamped = std.math.clamp(distance, attenuation.distance_min, attenuation.distance_max);
    return switch (attenuation.falloff) {
        .linear => 1 - (clamped - attenuation.distance_min) / (attenuation.distance_max - attenuation.distance_min),
        .inverse => attenuation.distance_min / (attenuation.distance_min + attenuation.rolloff * (clamped - attenuation.distance_min)),
        .exponential => std.math.pow(f32, clamped / attenuation.distance_min, -attenuation.rolloff),
    };
}
