//! One kind of short-lived camera-facing sprites, such as sparks or smoke,
//! flying out every way from a point. An effect is a list of these.

const DrawList = @import("DrawList.zig");
const Texture = @import("Texture.zig");

/// Plain data; copy freely.
pub const ParticleEmitter = @This();

/// A value picked evenly between two ends.
pub const Range = struct {
    min: f32,
    max: f32,

    /// The same value every time.
    pub fn exactly(value: f32) Range {
        return .{ .min = value, .max = value };
    }
};

count: u32,
/// Must stay alive while its particles do; null draws solid colour.
texture: ?Texture,
blend: DrawList.Sprite.Blend,
/// Must be over 0.
lifetime_seconds: Range,
/// m/s; negative flies inward, through the origin.
speed: Range = .exactly(0),
/// How far from the origin each one starts, m.
start_radius: Range = .exactly(0),
/// Width and height at birth and at death, m.
size_start: Range,
size_end: Range,
color_start: DrawList.Color,
color_end: DrawList.Color,
/// m/s^2 pulling down; negative floats up.
gravity: f32 = 0,
/// How fast air slows it: speed falls by e every `1 / drag` seconds.
drag: f32 = 0,
/// Radians per second, either way.
spin: Range = .exactly(0),
