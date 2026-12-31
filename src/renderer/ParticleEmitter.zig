//! One kind of short-lived camera-facing sprites, such as sparks or smoke,
//! flying out every way from a point. An effect is a list of these, and so is `Weather`.

const core = @import("core");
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

/// What happens where particles meet the world: `Renderer.setParticleWorld`
/// and `Renderer.setParticleShapes`. They collide as points, but for `standoff`, and start no farther out than what is
/// solid lets them.
pub const Collision = struct {
    /// Share of its speed into a surface a particle leaves it with, 0 to 1:
    /// 0 lands dead.
    bounce: f32 = 0.3,
    /// Grip while sliding: 0 is ice, and at 1 it stays put on slopes up to 45 deg.
    friction: f32 = 0.5,
    /// How far before a wall of the world they stop, of their width at the time. With any, their picture also ends
    /// at what is solid round their middle: large soft ones would else show on its other side.
    standoff: f32 = 0,
};

/// How particles fade where they get near something solid, which else cuts them off along a line.
pub const Fade = struct {
    /// How far before it that starts, m. Over 0.
    reach: f32,
    /// 1 fades evenly; more is fainter near it, less stronger. Over 0.
    exponent: f32 = 1,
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
/// How much less they start and fly up and down than to the sides: 0 is all round, 1 level.
flatness: f32 = 0,
/// Width and height at birth and at death, m.
size_start: Range,
size_end: Range,
color_start: DrawList.Color,
color_end: DrawList.Color,
/// The share of its life over which it comes into sight, 0 to 1, its thickest parts first, as large ones would pop up at once with 0.
appear_share: f32 = 0,
/// m/s^2 pulling down; negative floats up.
gravity: f32 = 0,
/// How fast air slows it: speed falls by e every `1 / drag` seconds.
drag: f32 = 0,
/// How the air moves, m/s: what has `drag` is soon carried along, and what has little hardly at all. Weather has its own.
wind: core.math.Vec3 = .zero,
/// Radians per second, either way.
spin: Range = .exactly(0),
/// Null flies through everything, which is cheaper.
collision: ?Collision = null,
/// Null for as strong everywhere, as is best for small ones.
fade: ?Fade = null,
/// How long it lies where it landed, s, fading all the while; 0 for the rest
/// of its life. Only as `Weather`.
landed_seconds: f32 = 0,
/// How many times its size it gets there meanwhile, as a splash does; 1 stays as it is.
landed_growth: f32 = 1,
/// Drawn along the way it flies, as long as it gets in this time, s, and `size_start` wide, as what is too fast to be
/// seen as a dot: rain, sparks. 0 is a square that faces the eye.
streak_seconds: f32 = 0,
/// Whether the open sky lights it, and what `Renderer.setParticleLight` was given, as a small ball: its colours are then
/// how much of that it sends back. Otherwise it is as bright as they are, as what blends with `.additive` always is.
lit: bool = false,
/// Whether it must be drawn far to near. While nothing alive needs that, no
/// particle is sorted, which is most of what very many of them cost; those
/// that overlap may then swap from frame to frame, so turn it off for small or
/// sparse ones. Additive ones look the same in any order and never need it.
sorted: bool = true,
