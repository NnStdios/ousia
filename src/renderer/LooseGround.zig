//! Loose ground such as snow or sand lying on a level floor, which what
//! presses into it dents and which slides where it is too steep; see
//! `Renderer.setLooseGround`. Kept on the GPU as a height per cell, finer
//! near the camera.

const std = @import("std");
const core = @import("core");
const DrawList = @import("DrawList.zig");
const Texture = @import("Texture.zig");

const Vec3 = core.math.Vec3;

/// Plain data; copy freely.
pub const LooseGround = @This();

/// The floor's corner with the lowest x and z, world metres.
corner: Vec3,
/// Along x and z, m.
size: [2]f32,
/// Of a cell of the whole ground, m.
cell_size: f32 = 0.03,
/// Of a cell of the patch around the camera, m.
fine_cell_size: f32 = 0.01,
/// How far from the camera that patch goes, m.
fine_reach: f32 = 5,

/// The longest a side may be, m.
pub const side_max = 64;
/// The deepest it may lie or be piled up, m.
pub const depth_max = 2;
const cell_size_min = 0.004;
const cell_size_max = 0.25;
/// The most cells along a side, of all of it and of the patch.
pub const cells_max = 4096;

/// How it lies now; see `Renderer.stepLooseGround`.
pub const State = struct {
    /// How deep it is where nothing touched it, m. Nothing is drawn at 0.
    depth: f32 = 0,
    /// How much was ever added on top, m; what was pressed fills in as it grows.
    laid: f32 = 0,
    /// The share of `depth` by which it is thinner in places, 0 to 1.
    unevenness: f32 = 0.3,
    /// Steeper than this it slides.
    slide_degrees: f32 = 50,
    /// The same of what is packed hard.
    packed_slide_degrees: f32 = 82,
    /// Whether anything slides.
    settles: bool = true,
    /// Whether cells near the camera are finer.
    fine: bool = true,
    /// Whether it shades itself, in dents and behind rims.
    shades: bool = true,

    /// With every value one that can be drawn.
    pub fn clamped(state: State) State {
        var result = state;
        result.depth = finite(state.depth, 0, depth_max);
        result.laid = finite(state.laid, 0, std.math.floatMax(f32));
        result.unevenness = finite(state.unevenness, 0, 1);
        result.slide_degrees = finite(state.slide_degrees, 1, 89);
        result.packed_slide_degrees = finite(state.packed_slide_degrees, result.slide_degrees, 89);
        return result;
    }

    fn finite(value: f32, low: f32, high: f32) f32 {
        return if (std.math.isNan(value)) low else std.math.clamp(value, low, high);
    }
};

/// The underside of what presses into it, seen from above, and what it leaves
/// around: made once, given to `Renderer.setLooseGroundShapes`.
pub const Shape = struct {
    texels: *const [side * side]Texel,

    /// Texels along each side.
    pub const side = 128;
    /// How far the image goes, in the press's half width and half length.
    pub const reach = 1.5;

    pub const Texel = extern struct {
        /// How far down it presses, of the press's depth: 255 is all of it.
        pressed: u8,
        /// How high what it pushed aside is piled up, likewise.
        rim: u8,
    };

    /// Where the middle of texel `index` is, in half widths and half lengths.
    pub fn place(index: usize) [2]f32 {
        return .{ along(index % side), along(index / side) };
    }

    fn along(i: usize) f32 {
        return ((@as(f32, @floatFromInt(i)) + 0.5) / side * 2 - 1) * reach;
    }
};

/// The most shapes there can be.
pub const shapes_max = 16;
/// The most presses that are kept; the oldest go first.
pub const presses_max = 4096;

/// Something pressed into it once.
pub const Press = struct {
    /// World x and z of its middle.
    at: [2]f32,
    half_width: f32,
    half_length: f32,
    /// Where its length points, radians from +Z toward +X.
    turn: f32 = 0,
    /// How much of the depth there it takes away, 0 to 1.
    share: f32,
    /// How high its rim is, of what it took away.
    rim: f32 = 0,
    /// `State.laid` when it was made.
    laid: f32 = 0,
    /// Which of the shapes.
    shape: u32 = 0,

    /// Whether every value can be drawn.
    pub fn isValid(press: *const Press) bool {
        for ([_]f32{ press.at[0], press.at[1], press.turn, press.laid }) |value| if (!std.math.isFinite(value)) return false;
        for ([_]f32{ press.half_width, press.half_length }) |half| if (!(half > 0 and half <= half_max)) return false;
        for ([_]f32{ press.share, press.rim }) |value| if (!(value >= 0 and value <= 1)) return false;
        return press.shape < shapes_max;
    }

    const half_max = 16;

    /// How far from its middle it changes anything, m.
    pub fn reachOut(press: *const Press) f32 {
        return std.math.hypot(press.half_width, press.half_length) * Shape.reach;
    }
};

/// How a scene shows it; see `DrawList.loose_ground`.
pub const Draw = struct {
    /// Must have a shader, which finds the depth and how packed it is in
    /// `SurfaceInput.loose`. Read when the list is drawn, so it must stay alive until then.
    material: *const DrawList.Material,
    /// The baked light of the floor under it; as `DrawList.World.Surface`.
    lightmap: ?Texture = null,
    sky_lightmap: ?DrawList.World.SkyLightmap = null,
    /// Two rows: their dot products with (world x, world z, 1) are the place in those images.
    lightmap_place: [2][3]f32 = @splat(@splat(0)),
};

/// Why it cannot be made.
pub const Error = error{InvalidLooseGround};

/// Finds one with sides or cells that are no positive number or past their limits.
pub fn validate(ground: *const LooseGround) Error!void {
    for ([_]f32{ ground.corner.x, ground.corner.y, ground.corner.z }) |value| if (!std.math.isFinite(value)) return error.InvalidLooseGround;
    for (ground.size) |side| if (!(side > 0 and side <= side_max)) return error.InvalidLooseGround;
    for ([_]f32{ ground.cell_size, ground.fine_cell_size }) |size| if (!(size >= cell_size_min and size <= cell_size_max)) return error.InvalidLooseGround;
    if (!(ground.fine_reach > 0 and 2 * ground.fine_reach / ground.fine_cell_size <= cells_max - 128)) return error.InvalidLooseGround;
    if (@max(ground.size[0], ground.size[1]) / ground.cell_size > cells_max - 128) return error.InvalidLooseGround;
}

const testing = std.testing;

test "states no renderer can draw are made ones it can" {
    const state = (State{ .depth = std.math.nan(f32), .laid = -1, .slide_degrees = 85, .packed_slide_degrees = 20 }).clamped();
    try testing.expectEqual(0, state.depth);
    try testing.expectEqual(0, state.laid);
    try testing.expectEqual(85, state.packed_slide_degrees);
}

test "presses without a size, or past the shapes, are not valid" {
    const press: Press = .{ .at = .{ 1, 2 }, .half_width = 0.05, .half_length = 0.14, .share = 0.8 };
    try testing.expect(press.isValid());
    var bad = press;
    bad.half_width = 0;
    try testing.expect(!bad.isValid());
    bad = press;
    bad.at[1] = std.math.nan(f32);
    try testing.expect(!bad.isValid());
    bad = press;
    bad.shape = shapes_max;
    try testing.expect(!bad.isValid());
}
