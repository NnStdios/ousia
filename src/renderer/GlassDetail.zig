//! How glass gives up its costliest parts with distance, each step at a
//! distance of its own: full quality nearer, then faded or cut to a cheaper
//! way. Distances are for a piece 1 m across (its box's diagonal) seen 90 deg
//! across a 16:9 screen: a piece twice as big keeps its detail twice as far,
//! and zooming in pushes them away. So a distance is a size on screen: a
//! piece at distance D is about 1/D of the screen's height across.
//! The defaults give each part up only where the difference was not seen
//! (measured in `examples/glass` at 2560x1440). Plain data.

const std = @import("std");
const core = @import("core");

const GlassDetail = @This();
const Packed = core.material_format.GlassDetail;

/// How a step gives its part up.
pub const Mode = enum(u8) {
    /// Never: kept at any distance.
    off,
    /// All at once at `Step.distance`.
    cut,
    /// Gradually over `Step.fade` metres past `Step.distance`.
    fade,
};

/// One part given up with distance.
pub const Step = struct {
    mode: Mode,
    /// Metres; full quality nearer than this.
    distance: f32,
    /// Metres past `distance` over which a fading step is given up.
    fade: f32 = 0,

    /// How much of the part is given up at apparent distance `at`: 0 while
    /// kept, 1 once given up.
    pub fn amount(step: Step, at: f32) f32 {
        return switch (step.mode) {
            .off => 0,
            .cut => if (at > step.distance) 1 else 0,
            .fade => if (step.fade <= 0)
                (if (at > step.distance) 1 else 0)
            else
                std.math.clamp((at - step.distance) / step.fade, 0, 1),
        };
    }

    /// Distances multiplied by `scale`.
    pub fn scaled(step: Step, scale: f32) Step {
        return .{ .mode = step.mode, .distance = step.distance * scale, .fade = step.fade * scale };
    }
};

/// The projection scale (one over the tangent of half the vertical field of
/// view) distances are measured at: 90 deg across a 16:9 screen.
pub const reference_projection_scale: f32 = 16.0 / 9.0;

/// Dispersion's split into colours: fading shrinks the split to nothing,
/// then the glass is followed at one wavelength.
dispersion: Step = .{ .mode = .fade, .distance = 30, .fade = 30 },
/// Following bent light to what it meets inside and behind the glass in
/// full detail, given up for a rough trace with a third of the steps;
/// fading runs both.
trace: Step = .{ .mode = .cut, .distance = 80 },
/// Peeled layers of crossing or hollow glass, given up one at a time down
/// to one when fading.
layers: Step = .{ .mode = .fade, .distance = 80, .fade = 80 },
/// Bending what is behind at all: past it, glass only tints what is behind
/// by blending, with no copy or pause; fading blends into that look. Thick
/// clear glass loses the dark edges bending gives it, which stays visible
/// down to a few pixels, hence the distance.
refraction: Step = .{ .mode = .fade, .distance = 200, .fade = 100 },

/// Every part kept at any distance.
pub const full: GlassDetail = .{
    .dispersion = .{ .mode = .off, .distance = 0 },
    .trace = .{ .mode = .off, .distance = 0 },
    .layers = .{ .mode = .off, .distance = 0 },
    .refraction = .{ .mode = .off, .distance = 0 },
};

/// How far a piece `size` metres across, `distance` metres away, looks at
/// projection scale `projection_scale`, as `Step` distances are measured.
pub fn apparent(distance: f32, projection_scale: f32, size: f32) f32 {
    return distance * reference_projection_scale / (projection_scale * size);
}

/// The layers of `layers` kept at `amount` given up (`Step.amount`): all
/// at 0, one at 1, dropping one at a time in between.
pub fn layersKept(layers: u32, amount: f32) u32 {
    if (layers <= 1) return layers;
    const dropped: u32 = @intFromFloat(@floor(amount * @as(f32, @floatFromInt(layers - 1))));
    return layers - dropped;
}

/// A material's own detail, over the renderer's: each step it sets
/// replaces the renderer's, and `scale` multiplies all distances, so glass
/// never seen up close can take the cheaper ways sooner. Plain data.
pub const Override = struct {
    /// 0 gives every step up at any distance.
    scale: f32 = 1,
    dispersion: ?Step = null,
    trace: ?Step = null,
    layers: ?Step = null,
    refraction: ?Step = null,

    /// A packed material's (`core.material_format.GlassDetail`), whose
    /// numbers and drops a valid file has checked.
    pub fn fromPacked(stored: Packed) Override {
        var override: Override = .{ .scale = stored.distance_multiplier };
        inline for (Packed.steps) |name| {
            const step = @field(stored, name);
            const mode: ?Mode = switch (step.drop) {
                .renderers => null,
                .never => .off,
                .at_once => .cut,
                .fading => .fade,
                _ => unreachable, // refused by `material_format.Set.valid`
            };
            if (mode) |known| @field(override, name) = .{ .mode = known, .distance = step.distance, .fade = step.fade_distance };
        }
        return override;
    }

    /// `detail` as a material with this override has it.
    pub fn apply(override: Override, detail: GlassDetail) GlassDetail {
        var result = detail;
        inline for (.{ "dispersion", "trace", "layers", "refraction" }) |name| {
            if (@field(override, name)) |step| @field(result, name) = step;
            @field(result, name) = @field(result, name).scaled(override.scale);
        }
        return result;
    }
};

test "a fading step keeps everything to its distance and gives all up past its fade" {
    const step: Step = .{ .mode = .fade, .distance = 10, .fade = 4 };
    try std.testing.expectEqual(0, step.amount(10));
    try std.testing.expectEqual(0.5, step.amount(12));
    try std.testing.expectEqual(1, step.amount(20));
    const cut: Step = .{ .mode = .cut, .distance = 10, .fade = 4 };
    try std.testing.expectEqual(0, cut.amount(10));
    try std.testing.expectEqual(1, cut.amount(10.5));
    const off: Step = .{ .mode = .off, .distance = 0 };
    try std.testing.expectEqual(0, off.amount(1000));
}

test "layers drop one at a time, down to one" {
    try std.testing.expectEqual(4, layersKept(4, 0));
    try std.testing.expectEqual(4, layersKept(4, 0.3));
    try std.testing.expectEqual(3, layersKept(4, 0.34));
    try std.testing.expectEqual(1, layersKept(4, 1));
    try std.testing.expectEqual(1, layersKept(1, 1));
    try std.testing.expectEqual(0, layersKept(0, 1));
}

test "a material's override replaces its steps and scales every distance" {
    const own: Override = .{ .scale = 0.5, .trace = .{ .mode = .off, .distance = 3 } };
    const detail = own.apply(.{});
    try std.testing.expectEqual(Mode.off, detail.trace.mode);
    try std.testing.expectEqual(1.5, detail.trace.distance);
    try std.testing.expectEqual(100, detail.refraction.distance);
    try std.testing.expectEqual(50, detail.refraction.fade);
}

test "a packed material's detail keeps the renderer's steps it leaves alone" {
    const override: Override = .fromPacked(.{ .distance_multiplier = 2, .trace = .{ .drop = .never }, .refraction = .{ .drop = .fading, .distance = 5, .fade_distance = 3 } });
    try std.testing.expectEqual(2, override.scale);
    try std.testing.expectEqual(null, override.dispersion);
    try std.testing.expectEqual(Mode.off, override.trace.?.mode);
    try std.testing.expectEqual(Step{ .mode = .fade, .distance = 5, .fade = 3 }, override.refraction.?);
}

test "zooming in, or a bigger piece, pushes distances away" {
    try std.testing.expectEqual(10, apparent(10, reference_projection_scale, 1));
    try std.testing.expectEqual(2.5, apparent(10, 4 * reference_projection_scale, 1));
    try std.testing.expectEqual(5, apparent(10, reference_projection_scale, 2));
}
