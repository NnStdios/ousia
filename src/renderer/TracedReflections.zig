//! How shiny surfaces mirror moving things, by tracing rays; see
//! `Renderer.setTracedReflections`.

const std = @import("std");

/// Plain data.
pub const TracedReflections = @This();

/// The most `bounces`.
pub const bounces_limit = 4;

/// Does nothing on a GPU without ray tracing.
on: bool = false,
/// Surfaces as rough as this or rougher mirror only their reflection probes;
/// moving things fade out from half of it.
roughness_max: f32 = 0.3,
/// How many moving things a reflection may show one in another, 1 to `bounces_limit`.
bounces: u32 = 1,
/// How far away mirrored things are still shown, m; they fade out over its last fifth.
distance_max: f32 = 30,

/// With every value in its range.
pub fn clamped(reflections: TracedReflections) TracedReflections {
    return .{
        .on = reflections.on,
        .roughness_max = std.math.clamp(reflections.roughness_max, 0, 1),
        .bounces = std.math.clamp(reflections.bounces, 1, bounces_limit),
        .distance_max = @max(reflections.distance_max, 0.01),
    };
}
