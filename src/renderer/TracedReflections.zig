//! How shiny surfaces mirror moving things and the map, by tracing rays; see
//! `Renderer.setTracedReflections`.

const std = @import("std");

/// Plain data.
pub const TracedReflections = @This();

/// The most `bounces`.
pub const bounces_limit = 4;

/// Does nothing on a GPU without ray tracing.
on: bool = false,
/// Mirror the map itself too, with its materials and baked light, instead of
/// the reflection probes' pictures of it: sharp and in the right place, for
/// surfaces up to half as rough as `roughness_max`.
map: bool = true,
/// Surfaces as rough as this or rougher mirror only their reflection probes;
/// moving things fade out from half of it.
roughness_max: f32 = 0.3,
/// How many moving things a reflection may show one in another, 1 to `bounces_limit`.
bounces: u32 = 2,
/// How far away mirrored things are still shown, m; they fade out over its last fifth.
distance_max: f32 = 100,

/// With every value in its range.
pub fn clamped(reflections: TracedReflections) TracedReflections {
    return .{
        .on = reflections.on,
        .map = reflections.map,
        .roughness_max = std.math.clamp(reflections.roughness_max, 0, 1),
        .bounces = std.math.clamp(reflections.bounces, 1, bounces_limit),
        .distance_max = @max(reflections.distance_max, 0.01),
    };
}
