//! Loose ground such as snow or sand lying on the floors of a scene, which
//! what presses into it dents and which slides where it is too steep; see
//! `Renderer.setLooseGround`. The game finds the floors and says how much of it
//! each spot gets. What was pressed in is kept on the GPU as a height per
//! cell, finer near the camera, and only where there is any.

const std = @import("std");
const core = @import("core");
const DrawList = @import("DrawList.zig");
const LooseGroundOutline = @import("LooseGroundOutline.zig");
const Texture = @import("Texture.zig");
const noise = @import("noise_image.zig");

const Vec3 = core.math.Vec3;

/// Plain data; copy freely. What it points to must stay as it is until another is set.
pub const LooseGround = @This();

/// World x and z of the first corner of the sheets at `.{ 0, 0 }`.
origin: [2]f32,
/// How far apart samples are, m.
spacing: f32 = 0.08,
sheets: []const Sheet,
/// `samples_per_sheet` for each of `sheets`.
samples: []const Sample,
/// `Outline.of` each of `sheets`, which takes long for those of a whole map.
outlines: []const Outline,
/// How many times finer cells are near the camera than elsewhere, where a
/// sheet has 32 along each side: a power of 2.
fine_parts: u32 = 4,
/// How far from the camera those go, m, for 4 of them; see `fineReach`.
fine_reach: f32 = 16,

/// How far it hangs down over the edge of a floor at most, m. Must match `lip_hangs` in `shaders/loose_ground.slang`.
pub const lip_most = 0.07;
/// The same for a sheet's own mesh, and how far it stands out past the edge. Must match `round_most` there.
pub const skin_wraps_most = 0.25;

/// Squares between samples along each side of a sheet.
pub const sheet_quads = 16;
/// Samples along each side: those of its corners, and one more all around it, which the sheets beside it have too.
pub const sheet_side = sheet_quads + 3;
pub const samples_per_sheet = sheet_side * sheet_side;
/// The most sheets there can be.
pub const sheets_max = 16384;
/// The most a spot can get, of what lies in the open; see `Renderer.setLooseGroundShares`. Must match `share_most` in `shaders/loose_ground_sim.slang`.
pub const share_most = 2;
/// The most of `fine_parts`.
pub const fine_parts_max = 8;
/// m
const fine_reach_most = 16;
/// The deepest it may lie or be piled up, m.
pub const depth_max = 2;

pub const Outline = LooseGroundOutline;

/// A square piece of one storey's floors that hang together. Where floors lie
/// above each other, a place has several.
pub const Sheet = struct {
    /// Counted in sheets from the origin, along x and z.
    at: [2]i32,
    /// What its samples' heights are measured from, world m.
    base: f32,
    /// The sheets it goes on into, by `neighbors`, or `none`. Each must name the other.
    links: [8]u32 = @splat(none),

    pub const none = std.math.maxInt(u32);
    /// Along x and z, in the order of `links`. Must match `neighbors` in `shaders/loose_ground_sim.slang`.
    pub const neighbors = [_][2]i32{ .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ -1, 0 }, .{ 1, 0 }, .{ -1, 1 }, .{ 0, 1 }, .{ 1, 1 } };

    /// Which of `neighbors` is `step`.
    pub fn neighborAt(comptime step: [2]i32) usize {
        return comptime for (neighbors, 0..) |to, i| {
            if (to[0] == step[0] and to[1] == step[1]) break i;
        } else unreachable;
    }

    /// Which of `neighbors` lies opposite.
    pub fn opposite(neighbor: usize) usize {
        return neighbors.len - 1 - neighbor;
    }
};

/// A spot of the floor. Between samples all of it is blended. Must match `Sample` in `shaders/loose_ground_sim.slang`.
pub const Sample = extern struct {
    /// Height over the sheet's base, m. Past the floor's end, as it would go on.
    height: f16,
    /// 0 where the ground is cut off, more inside and less outside; past the end of either this or
    /// `inside_other` there is none. The same for both but near a corner, where each has the line of one side of it.
    inside: f16,
    /// The next one down a little, such as a step, and the next deep one, for blending between samples not to
    /// mix the two. The ground gets thin toward either.
    ledges: [2]Ledge = @splat(.{}),
    /// Where the spot is in the images of its baked light, 65535 for 1.
    light: [2]u16,
    /// The same of what the ground goes round to there, such as the side of a crate below its edge, and how much of
    /// its light is from that: more than 1 past the edge, for it to be 1 at it.
    light_beside: [2]u16 = @splat(0),
    beside: f16 = 0,
    /// See `inside`.
    inside_other: f16,
    /// How it wraps round the edge of the floor there; without any it ends straight down.
    lip: Lip = .{},

    /// How far inside of both ends of the ground it is, below 0 past either.
    pub fn insideOf(sample: *const Sample) f32 {
        return @min(sample.inside, sample.inside_other);
    }
};

/// How the ground wraps round an edge: known of all samples near one, and alike for all sheets that have the sample, or
/// there are cracks. Blended between them, so that corners are round.
pub const Lip = extern struct {
    /// Away from the floor, along x and z, up to 127 long, and shorter where edges face away from each other.
    out: [2]i8 = .{ 0, 0 },
    /// How far off a wall is that the edge runs into without it sticking out past that, below 0 on past it: there
    /// the lip ends. 127 is `room_most`.
    room: i8 = 0,
    /// How far out something is in the way, likewise.
    free: i8 = 0,

    /// As far off as neither matters any more, m. Must match `lip_room_most` in `shaders/loose_ground.slang`.
    pub const room_most = 0.2;

    /// `out` at most 1 long, the others m.
    pub fn of(out: [2]f32, room: f32, free: f32) Lip {
        return .{ .out = .{ partOf(out[0]), partOf(out[1]) }, .room = partOf(room / room_most), .free = partOf(free / room_most) };
    }

    fn partOf(value: f32) i8 {
        return @intFromFloat(@round(std.math.clamp(value, -1, 1) * 127));
    }
};

/// Where a floor drops; see `Sample.ledges`.
pub const Ledge = extern struct {
    /// How far off that is, m; below 0 past it.
    away: f16 = far_off,
    /// How far it drops there, m.
    drop: f16 = 0,

    /// As far off as one matters for nothing any more, m.
    pub const far_off = 5;
};

/// How it lies now; see `Renderer.stepLooseGround`.
pub const State = struct {
    /// How deep it is where nothing touched it, m. Nothing is drawn at 0.
    depth: f32 = 0,
    /// How much was ever added on top of what lies in the open, m, best growing a little every
    /// frame. What was pressed fills in by it, slower where less of the ground lies.
    laid: f32 = 0,
    /// The share of `depth` by which it is thinner in places, 0 to 1, where it is as wavy as a rule.
    unevenness: f32 = 0.35,
    /// How wavy it is, of that, where it is the least and where the most, which goes over into each other every few
    /// metres: 0 for flat. Its edges by the meshes of `Renderer.setLooseGroundSkin` go by it too.
    waviness: [2]f32 = .{ 1, 1 },
    /// How far it wraps round the edges of floors by the meshes of `Renderer.setLooseGroundSkin`, of what it does as a rule; what it stands out and hangs down there is `skin_wraps_most`, m, at most.
    overhang: f32 = 1,
    /// The share of the ground, in patches, where `bare_depth`, m, less lies than elsewhere; which ones is up to `bare_seed`. As `patchesAt` in `shaders/ousia_noise.slang` has them, for overlays to agree.
    bare_share: f32 = 0,
    bare_depth: f32 = 0,
    bare_seed: f32 = 0,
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
    /// Whether sheets are drawn by the meshes of `Renderer.setLooseGroundSkin`, those that have one.
    has_skin: bool = false,

    /// With every value one that can be drawn.
    pub fn clamped(state: State) State {
        var result = state;
        result.depth = finite(state.depth, 0, depth_max);
        result.laid = finite(state.laid, 0, std.math.floatMax(f32));
        result.unevenness = finite(state.unevenness, 0, 1);
        for (&result.waviness) |*wavy| wavy.* = finite(wavy.*, 0, 10);
        result.waviness[1] = @max(result.waviness[0], result.waviness[1]);
        result.overhang = finite(state.overhang, 0, 10);
        result.bare_share = finite(state.bare_share, 0, 1);
        result.bare_depth = finite(state.bare_depth, 0, depth_max);
        result.bare_seed = finite(state.bare_seed, 0, 1000);
        result.slide_degrees = finite(state.slide_degrees, 1, 89);
        result.packed_slide_degrees = finite(state.packed_slide_degrees, result.slide_degrees, 89);
        return result;
    }

    /// How much lies at `at` on a floor, world m, that gets `share` of what lies in the open, m: with its unevenness
    /// and patches, but untouched and far from any ledge. As `untouchedAt` in `shaders/loose_ground.slang` has it up close.
    pub fn depthAt(state: *const State, share: f32, at: Vec3) f32 {
        const turned: [3]f32 = .{ 0.8 * at.x - 0.6 * at.z, 2.3 * at.y, 0.6 * at.x + 0.8 * at.z };
        const large = noise.noisePairAt(.{ turned[0] * 0.8, turned[1] * 0.8, turned[2] * 0.8 });
        const small = noise.noiseAt(.{ turned[0] * 2.9 + 17, turned[1] * 2.9 + 17, turned[2] * 2.9 + 17 });
        const full = state.depth * share * (1 - state.thinnerBy(large[1]) * (0.55 * large[0] + 0.45 * small));
        if (state.bare_depth <= 0 or full <= 0) return full;
        return @max(full - state.bare_depth * noise.patchesAt(.{ at.x, at.y, at.z }, state.bare_share, state.bare_seed), 0);
    }

    /// The share by which it is thinner at most, by a noise.
    fn thinnerBy(state: *const State, wavers: f32) f32 {
        const over = std.math.clamp((wavers - 0.3) / 0.4, 0, 1);
        return @min(state.unevenness * std.math.lerp(state.waviness[0], state.waviness[1], over * over * (3 - 2 * over)), thinner_most);
    }

    /// However wavy, some is left everywhere. Must match `thinner_most` in `shaders/loose_ground.slang`.
    const thinner_most = 0.85;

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
/// The most presses that are kept, each in a place of its own that the caller gives it.
pub const presses_max = 8192;
/// The most in a frame that are not (`Renderer.pressLooseGroundNow`).
pub const passing_max = 256;
/// Of both.
pub const places_max = presses_max + passing_max;

/// Something pressed into it once.
pub const Press = struct {
    /// Its middle, on the floor. It reaches floors that are higher or lower by
    /// no more than a walkable slope would make them, unless it is a `ball`.
    at: Vec3,
    half_width: f32,
    half_length: f32,
    /// Where its length points, radians from +Z toward +X.
    turn: f32 = 0,
    /// How much of the depth there it takes away, 0 to 1.
    share: f32,
    /// How far over `at` its underside is at its back and at its front end, m: what lies
    /// lower stays, so that what flies in or skips leaves no more than it went through. Both 0
    /// follows the floor, however it slopes. Not for a `ball`.
    over: [2]f32 = .{ 0, 0 },
    /// `State.depth` when it was made: ground laid later makes it no deeper.
    depth: f32 = depth_max,
    /// How high its rim is, of what it took away.
    rim: f32 = 0,
    /// How much it packs what is round it, 0 to 1, out to where its rim ends: packed walls stand steeper.
    packs: f32 = 0.6,
    /// `State.laid` when it was made.
    laid: f32 = 0,
    /// Which of the shapes.
    shape: u32 = 0,
    /// Whether it goes as far up and down as to its sides, such as a blast: `at`
    /// may be over the floor then, and what lies lower than it reaches stays.
    ball: bool = false,
    /// What is in a ball's way; null for nothing.
    spread: ?Spread = null,

    /// What `physics.Spread` found from `at`, in the image of `Renderer.setLooseGroundSpreads`.
    pub const Spread = struct {
        /// Which of the image's places.
        place: u32,
        /// m.
        cell_size: f32,
    };

    /// Whether every value can be drawn.
    pub fn isValid(press: *const Press) bool {
        for ([_]f32{ press.at.x, press.at.y, press.at.z, press.turn, press.laid, press.over[0], press.over[1] }) |value| if (!std.math.isFinite(value)) return false;
        for ([_]f32{ press.half_width, press.half_length }) |half| if (!(half > 0 and half <= half_max)) return false;
        for ([_]f32{ press.share, press.rim, press.packs }) |value| if (!(value >= 0 and value <= 1)) return false;
        if (press.spread) |spread| if (!(spread.cell_size > 0) or spread.place >= SpreadImage.places) return false;
        return press.depth >= 0 and press.depth <= depth_max and press.shape < shapes_max;
    }

    const half_max = 16;

    /// How far up and down it is a ball for, m.
    pub fn radius(press: *const Press) f32 {
        return @min(press.half_width, press.half_length);
    }

    /// How far from its middle it changes anything, m.
    pub fn reachOut(press: *const Press) f32 {
        return std.math.hypot(press.half_width, press.half_length) * Shape.reach;
    }
};

/// How the image of what is in the way of balls is laid out: an
/// `r8_coverage` texture with a square for each, in which the slices of its cells,
/// by height, are five to a row. Must match `shaders/ousia_spread.slang`.
pub const SpreadImage = struct {
    /// Along each side of the grid.
    pub const cells = 25;
    const slices_across = 5;
    /// Texels along each side of one.
    pub const place_side = cells * slices_across;
    pub const places_across = 16;
    pub const places = places_across * places_across;
    /// Texels along each side of the image.
    pub const side = places_across * place_side;
    /// The longest way round that is told apart, in cells.
    const detour_most = 16;

    /// Where the cell at x, y, and z is, among the texels of a place.
    pub fn texelOf(at: [3]usize) usize {
        const row = at[1] / slices_across * cells + at[2];
        return row * place_side + at[1] % slices_across * cells + at[0];
    }

    /// The texel for a way round `detour` cells longer than straight through; null for no way.
    pub fn valueOf(detour: ?f32) u8 {
        return @intFromFloat(@round(std.math.clamp((detour orelse detour_most) / detour_most, 0, 1) * 255));
    }
};

/// How a scene shows it; see `DrawList.loose_ground`.
pub const Draw = struct {
    /// Must have a shader, which finds the depth and how packed it is in
    /// `SurfaceInput.loose`. Read when the list is drawn, so it must stay alive until then.
    material: *const DrawList.Material,
    /// The baked light of the floors under it, all in the same images; as `DrawList.World.Surface`.
    lightmap: ?Texture = null,
    sky_lightmap: ?DrawList.World.SkyLightmap = null,
    /// What is cut out of it, at most `tunnels_max`, such as by shots. Read when the list is drawn, too. Those that
    /// only get narrower cost less than others that change.
    tunnels: []const Tunnel = &.{},
};

/// The most tunnels there may be; those after them are left out.
pub const tunnels_max = 4096;

/// A round tunnel through the ground, world m. It may go on far out of it, where nothing is seen of it.
pub const Tunnel = extern struct {
    from: [3]f32,
    half_width: f32,
    to: [3]f32,
    /// 1 where it ends round in the ground at `to`, 0 where it goes on out of it.
    is_closed: u32 = 0,
};

/// Why it cannot be made.
pub const Error = error{InvalidLooseGround};

/// Finds one with sizes that are no positive number or past their limits, or
/// links that do not fit.
pub fn validate(ground: *const LooseGround) Error!void {
    for (ground.origin) |value| if (!std.math.isFinite(value)) return error.InvalidLooseGround;
    if (!(ground.spacing >= 0.01 and ground.spacing <= 1)) return error.InvalidLooseGround;
    if (!std.math.isPowerOfTwo(ground.fine_parts) or ground.fine_parts > fine_parts_max) return error.InvalidLooseGround;
    if (!(ground.fine_reach > 0 and ground.fine_reach <= fine_reach_most)) return error.InvalidLooseGround;
    if (ground.sheets.len > sheets_max or ground.samples.len != ground.sheets.len * samples_per_sheet or ground.outlines.len != ground.sheets.len) return error.InvalidLooseGround;
    for (ground.sheets, 0..) |*sheet, i| {
        if (!std.math.isFinite(sheet.base)) return error.InvalidLooseGround;
        for (sheet.links, Sheet.neighbors, 0..) |link, to, side| {
            if (link == Sheet.none) continue;
            if (link >= ground.sheets.len) return error.InvalidLooseGround;
            const other = &ground.sheets[link];
            if (other.at[0] != sheet.at[0] + to[0] or other.at[1] != sheet.at[1] + to[1]) return error.InvalidLooseGround;
            if (other.links[Sheet.opposite(side)] != i) return error.InvalidLooseGround;
        }
    }
}

/// How far from the camera finer cells go, m: nearer the smaller they are, so that there are about as many.
pub fn fineReach(ground: *const LooseGround) f32 {
    return @min(ground.fine_reach * 4 / @as(f32, @floatFromInt(ground.fine_parts)), fine_reach_most);
}

/// Of a sheet, m.
pub fn sheetSize(ground: *const LooseGround) f32 {
    return ground.spacing * sheet_quads;
}

/// World x and z of the first corner of `sheet`.
pub fn cornerOf(ground: *const LooseGround, sheet: *const Sheet) [2]f32 {
    var corner: [2]f32 = undefined;
    for (&corner, ground.origin, sheet.at) |*to, from, at| to.* = from + @as(f32, @floatFromInt(at)) * ground.sheetSize();
    return corner;
}

/// The samples of the sheet `index`.
pub fn samplesOf(ground: *const LooseGround, index: usize) *const [samples_per_sheet]Sample {
    return ground.samples[index * samples_per_sheet ..][0..samples_per_sheet];
}

/// Of a sample within its sheet, `x` and `z` counted from the first corner, -1 to `sheet_quads` + 1.
pub fn sampleIndex(x: i32, z: i32) usize {
    return @intCast((z + 1) * sheet_side + x + 1);
}

/// World heights of a floor and of what lies on it untouched, m.
pub const Top = struct { floor: f32, top: f32 };

/// How high it is drawn on the sheet `index` at world `x` and `z`, untouched and up close, `shares` being as
/// `Renderer.setLooseGroundShares` got them; null where none is drawn, or that is not over the sheet. As
/// `looseTopAt` in `shaders/ousia_surface.slang` has it.
pub fn topAt(ground: *const LooseGround, index: usize, shares: []const u8, x: f32, z: f32, state: *const State) ?Top {
    const sheet = &ground.sheets[index];
    const corner = ground.cornerOf(sheet);
    const at = [2]f32{ (x - corner[0]) / ground.spacing, (z - corner[1]) / ground.spacing };
    if (@min(at[0], at[1]) < 0 or @max(at[0], at[1]) > sheet_quads) return null;
    const low = [2]f32{ @min(@floor(at[0]), sheet_quads - 1), @min(@floor(at[1]), sheet_quads - 1) };
    const samples = ground.samplesOf(index);
    // Height, both of inside, and how far off and how deep each ledge is.
    var blended: @Vector(7, f32) = @splat(0);
    var share: f32 = 0;
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |step| {
        const own = (1 - @abs(at[0] - low[0] - step[0])) * (1 - @abs(at[1] - low[1] - step[1]));
        const place = sampleIndex(@intFromFloat(low[0] + step[0]), @intFromFloat(low[1] + step[1]));
        const sample = &samples[place];
        const values: @Vector(7, f32) = .{ sample.height, sample.inside, sample.inside_other, sample.ledges[0].away, sample.ledges[0].drop, sample.ledges[1].away, sample.ledges[1].drop };
        blended += values * @as(@Vector(7, f32), @splat(own));
        share += own * @as(f32, @floatFromInt(shares[index * samples_per_sheet + place])) / 255 * share_most;
    }
    const floor = sheet.base + blended[0];
    const full = state.depthAt(share, .{ .x = x, .y = floor, .z = z });
    const drawn = Outline.drawnAt(@min(blended[1], blended[2]), .{ .{ .away = @floatCast(blended[3]), .drop = @floatCast(blended[4]) }, .{ .away = @floatCast(blended[5]), .drop = @floatCast(blended[6]) } }, full) orelse return null;
    return .{ .floor = floor, .top = floor + drawn };
}

const testing = std.testing;

test "what lies at a spot is as high as it is drawn, and ends where the floor does" {
    // A floor that ends at x = 0.5 m, 1 m over what is beside it.
    var samples: [samples_per_sheet]Sample = undefined;
    for (0..sheet_side) |z| for (0..sheet_side) |x| {
        const away = 0.5 - (@as(f32, @floatFromInt(x)) - 1) * 0.08;
        samples[z * sheet_side + x] = .{ .height = 0.25, .inside = @floatCast(away), .inside_other = @floatCast(away), .ledges = .{ .{}, .{ .away = @floatCast(away), .drop = 1 } }, .light = .{ 0, 0 } };
    };
    const sheets = [_]Sheet{.{ .at = .{ 0, 0 }, .base = 3 }};
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    const shares: [samples_per_sheet]u8 = @splat(255);
    const state: State = .{ .depth = 0.2, .unevenness = 0 };
    // Less than `depth` times its share, as it rises out of what is painted on the floor.
    const middle = ground.topAt(0, &shares, 0.01, 0.3, &state).?;
    try testing.expectEqual(3.25, middle.floor);
    try testing.expect(middle.top > 3.25 + 0.3 and middle.top < 3.25 + 0.4);
    var before = middle.top;
    for ([_]f32{ 0.2, 0.3, 0.4, 0.45, 0.49 }) |x| {
        const top = ground.topAt(0, &shares, x, 0.3, &state).?.top;
        try testing.expect(top < before);
        before = top;
    }
    // It has a side there, just before the end.
    try testing.expect(before > 3.25 + 0.1 and before < 3.25 + 0.15);
    try testing.expectEqual(null, ground.topAt(0, &shares, 0.503, 0.3, &state));
    try testing.expectEqual(null, ground.topAt(0, &shares, -0.01, 0.3, &state));
}

test "how wavy it lies stays between the least and the most asked for, and never bares the floor" {
    const spread = struct {
        fn of(waviness: [2]f32) [2]f32 {
            const state = (State{ .depth = 0.4, .waviness = waviness }).clamped();
            var low = std.math.floatMax(f32);
            var high: f32 = 0;
            for (0..4000) |i| {
                const along = 0.13 * @as(f32, @floatFromInt(i));
                const depth = state.depthAt(1, .{ .x = along, .y = 1.5, .z = 0.37 * along });
                low = @min(low, depth);
                high = @max(high, depth);
            }
            return .{ low, high };
        }
    }.of;
    try testing.expectEqual([2]f32{ 0.4, 0.4 }, spread(.{ 0, 0 }));
    const least = spread(.{ 0.5, 0.5 });
    const most = spread(.{ 1.6, 1.6 });
    const both = spread(.{ 0.5, 1.6 });
    try testing.expect(most[0] < least[0] - 0.03);
    try testing.expect(both[0] >= most[0] and both[0] < least[0]);
    try testing.expect(both[1] <= 0.4);
    try testing.expect(spread(.{ 10, 10 })[0] > 0.05);
}

test "states no renderer can draw are made ones it can" {
    const state = (State{ .depth = std.math.nan(f32), .laid = -1, .slide_degrees = 85, .packed_slide_degrees = 20 }).clamped();
    try testing.expectEqual(0, state.depth);
    try testing.expectEqual(0, state.laid);
    try testing.expectEqual(85, state.packed_slide_degrees);
}

test "presses without a size, or past the shapes, are not valid" {
    const press: Press = .{ .at = .{ .x = 1, .y = 0, .z = 2 }, .half_width = 0.05, .half_length = 0.14, .share = 0.8 };
    try testing.expect(press.isValid());
    var bad = press;
    bad.half_width = 0;
    try testing.expect(!bad.isValid());
    bad = press;
    bad.at.z = std.math.nan(f32);
    try testing.expect(!bad.isValid());
    bad = press;
    bad.shape = shapes_max;
    try testing.expect(!bad.isValid());
}

test "sheets that do not name each other, or not one beside them, are not valid" {
    var samples: [2 * samples_per_sheet]Sample = @splat(.{ .height = 0, .inside = 1, .inside_other = 1, .light = .{ 0, 0 } });
    var sheets = [_]Sheet{ .{ .at = .{ 0, 0 }, .base = 0 }, .{ .at = .{ 1, 0 }, .base = 0 } };
    const outlines: [2]Outline = @splat(.{ .low = 0, .high = 0, .errors = @splat(0), .covered = std.math.maxInt(u64) });
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &outlines };
    try ground.validate();
    sheets[0].links[4] = 1;
    try testing.expectError(error.InvalidLooseGround, ground.validate());
    sheets[1].links[3] = 0;
    try ground.validate();
    sheets[1].at[0] = 2;
    try testing.expectError(error.InvalidLooseGround, ground.validate());
}
