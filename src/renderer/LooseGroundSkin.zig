//! The surface of loose ground as closed meshes, one for each sheet, or for several at one place whose floors join: its top, and rows of corners
//! that go round each edge from there and in under it. Made once by `LooseGroundSkinMaker`, for any depth: how high it
//! lies and how far it stands out is worked out as it is drawn, from what each corner knows of the edges near it.
//! Each is there in several levels, one coarser than the other. Between two of them corners slide onto others, by how far off each is
//! by itself, so that nothing jumps and sheets next to each other need not know of one another.

const std = @import("std");
const core = @import("core");

/// Plain data; see `Renderer.setLooseGroundSkin`.
pub const LooseGroundSkin = @This();

vertices: []const Vertex,
/// Three for each triangle, counted from its piece's first vertex.
indices: []const u16,
rings: []const Ring,
runs: []const Run,
pieces: []const Piece,
/// By sheet, the number of the piece that is all of it, or `none`. Floors at one place that a gap parts share one.
by_sheet: []const u32,

pub const none = std.math.maxInt(u32);

/// Pieces of an edge that are drawn as one, at most. Must match `skin_run` in `shaders/loose_ground_draw.slang`.
pub const run_quads = 8;

/// Of the finest first.
pub const level_count = 6;

/// From how far to how far off corners that the next level does not have slide, m, by level. The least between two is more
/// than a piece is large, so that none slides onto one that itself is on its way. Must match `skin_slides` in
/// `shaders/loose_ground.slang`.
pub const slides = [level_count - 1][2]f32{ .{ 2, 6 }, .{ 9, 13.5 }, .{ 16.5, 25 }, .{ 28, 48 }, .{ 51, 96 } };
/// So much farther off a piece has to be, m, for the eyes of a headset.
const slides_past = 0.2;
/// How many times as far off a piece gets coarser if anything was pressed into it, as a footprint is no wider than the
/// corners of the next level are apart. Must match `skin_pressed_reach` in `shaders/loose_ground.slang`.
pub const pressed_reach = 2;
/// Nearer than this, m, the triangles of what was pressed in are divided into finer ones. Must match `finer_mesh.y` in
/// `shaders/loose_ground_draw.slang`.
pub const finer_reach = 14;
/// Added to the first instance of what is drawn of such a piece. Must match `skin_pressed` in `shaders/loose_ground.slang`.
pub const pressed_instance = 1 << 31;
/// The same of the lower side of a top, right over its floor. Must match `skin_under` there.
pub const under_instance = 1 << 30;

/// A corner of the top. Must match `SkinVertex` in `shaders/loose_ground.slang`.
pub const Vertex = extern struct {
    /// On the floor, world m.
    at: [3]f32,
    /// How far off the deep edges are, m, smoothly where there are several.
    away: f16,
    /// How far it drops there, m.
    drop: f16,
    /// The same of steps, down which what lies there goes on.
    step: Step = .{},
    /// Which way `away` grows, along x and z, 127 for as much as one goes.
    toward: [2]i8,
    /// How the floor rises, along x and z, 127 for `slope_most`.
    slope: [2]i8,
    of: packed struct(u32) {
        /// How near a gap is that it closes, from 0 as far off as `gap_reach` to 255 at it. Those count for none of the others.
        gap: u8 = 0,
        /// The one that says how much lies there.
        sheet: u20,
        /// Whether it is that of a ring, where the top ends or its sheet does.
        is_on_ring: bool = false,
        /// The last level that it is in, where it slides onto another; `stays` for none.
        leaves: u3 = stays,
    },
    /// As `toward`, away from the gap.
    from_gap: [2]i8 = @splat(0),
    /// The vertex it slides onto then, from its piece's first.
    onto: u16 = 0,
    /// Where its light is to be read, from `at` along x and z, in parts of `light_part` m.
    light: [2]i16 = @splat(0),
    /// How many times what the samples say lies there; `as_told` for just that.
    heap: Heap = .as_told,

    /// Must match `SkinVertex.heap` in `shaders/loose_ground.slang`.
    pub const Heap = packed struct(u32) {
        /// 4095 for `share_most`.
        share: u12,
        /// How that rises along x and z, 1/m, 511 for `rise_most`.
        rises_x: i10 = 0,
        rises_z: i10 = 0,

        pub const as_told: Heap = .{ .share = 0 };
        pub const share_most = 4;
        pub const rise_most = 32;

        pub fn of(share: f32, rises: [2]f32) Heap {
            return .{ .share = @max(@as(u12, @intFromFloat(@round(std.math.clamp(share / share_most, 0, 1) * std.math.maxInt(u12)))), 1), .rises_x = riseOf(rises[0]), .rises_z = riseOf(rises[1]) };
        }

        fn riseOf(rise: f32) i10 {
            return @intFromFloat(@round(std.math.clamp(rise / rise_most, -1, 1) * std.math.maxInt(i10)));
        }
    };

    /// Must match `SkinVertex.step` in `shaders/loose_ground.slang`.
    pub const Step = packed struct(u32) {
        /// 1023 for `away_most` or more.
        away: u10 = std.math.maxInt(u10),
        /// 1023 for `drop_most`.
        drop: u10 = 0,
        /// As `toward`, 31 for as much as one goes.
        toward_x: i6 = 0,
        toward_z: i6 = 0,

        /// m.
        pub const away_most = 1.25;
        pub const drop_most = 0.75;

        pub fn of(away: f32, drop: f32, toward: [2]f32) Step {
            return .{ .away = partOf(away / away_most), .drop = partOf(drop / drop_most), .toward_x = wayOf(toward[0]), .toward_z = wayOf(toward[1]) };
        }

        /// How far it drops, m.
        pub fn dropOf(step: Step) f32 {
            return @as(f32, @floatFromInt(step.drop)) / std.math.maxInt(u10) * drop_most;
        }

        fn partOf(value: f32) u10 {
            return @intFromFloat(@round(std.math.clamp(value, 0, 1) * std.math.maxInt(u10)));
        }

        fn wayOf(value: f32) i6 {
            return @intFromFloat(@round(std.math.clamp(value, -1, 1) * std.math.maxInt(i6)));
        }
    };

    pub const stays = 7;
    /// Must match `SkinVertex.lightAt` in `shaders/loose_ground.slang`.
    pub const light_part = 1e-4;
    pub const slope_most = 1.5;
    /// m.
    pub const gap_reach = 0.1;
};

/// A corner of the top that lies on an edge. Must match `SkinRing` in `shaders/loose_ground.slang`.
pub const Ring = extern struct {
    /// Its number among all vertices.
    vertex: u32,
    /// Away from the floor, along x and z, 127 long.
    out: [2]i8,
    /// How much of a wall is there, 255 for all, so that it neither stands out nor hangs down.
    wall: u8,
    /// How wide the gap is there, 254 for `gap_most`; `seam` where no floor ends, but the sheet, and the next one goes on.
    width: u8,
    /// How much of a gap is there, 255 for all; the rest is a ledge.
    gap: u8 = 0,
    /// How far the floor drops right past the edge, or how much higher the next one is at a wall, 0 for none near, 255 for `over_most` or more.
    over: u8 = 0,
    /// How much of what wraps round it there is, 255 for all.
    wraps: u8 = 255,
    /// How many rings after it the one is that it slides onto at its run's level, 0 for none.
    back: i8 = 0,

    pub const over_most = 1.0;
    pub const gap_most = 0.2;
    pub const seam = 255;
};

/// Consecutive rings. Must match `SkinRun` in `shaders/loose_ground.slang`.
pub const Run = extern struct {
    first: u32,
    /// At most `run_quads` + 1.
    count: u16,
    level: u16,
};

pub const Piece = struct {
    first_vertex: u32,
    vertex_count: u32,
    /// Round all of its vertices.
    box: core.math.Aabb,
    levels: [level_count]Level,

    pub const Level = struct {
        first_index: u32,
        index_count: u32,
        first_run: u32,
        run_count: u32,
        /// How many of those, the last ones, are all `Ring.seam`.
        seam_count: u32 = 0,

        /// How many go round an edge, the first ones.
        pub fn edgeCount(level: *const Level) u32 {
            return level.run_count - level.seam_count;
        }
    };

    /// How far the nearest of its box is from `eye`, m.
    pub fn awayFrom(piece: *const Piece, eye: core.math.Vec3) f32 {
        const near = core.math.Vec3{
            .x = std.math.clamp(eye.x, piece.box.min.x, piece.box.max.x),
            .y = std.math.clamp(eye.y, piece.box.min.y, piece.box.max.y),
            .z = std.math.clamp(eye.z, piece.box.min.z, piece.box.max.z),
        };
        return near.sub(eye).length();
    }

    /// The coarsest whose corners are all where they belong, seen from `eye`, `is_pressed` being whether anything was pressed into it.
    pub fn levelFrom(piece: *const Piece, eye: core.math.Vec3, is_pressed: bool) u3 {
        const away = piece.awayFrom(eye) / @as(f32, if (is_pressed) pressed_reach else 1);
        var level: u3 = 0;
        while (level < slides.len and away > slides[level][1] + slides_past) level += 1;
        return level;
    }
};

pub const Error = error{InvalidLooseGroundSkin};

/// Finds one whose numbers do not fit each other or a ground of `sheet_count` sheets: what is read through those stops
/// the graphics card.
pub fn validate(skin: *const LooseGroundSkin, sheet_count: usize) Error!void {
    for (skin.vertices) |*vertex| if (vertex.of.sheet >= sheet_count) return error.InvalidLooseGroundSkin;
    for (skin.rings) |*ring| if (ring.vertex >= skin.vertices.len) return error.InvalidLooseGroundSkin;
    if (skin.by_sheet.len != sheet_count) return error.InvalidLooseGroundSkin;
    for (skin.by_sheet) |number| if (number != none and number >= skin.pieces.len) return error.InvalidLooseGroundSkin;
    for (skin.runs) |run| {
        if (run.count < 2 or run.count > run_quads + 1 or run.level >= level_count) return error.InvalidLooseGroundSkin;
        if (run.first > skin.rings.len or run.count > skin.rings.len - run.first) return error.InvalidLooseGroundSkin;
    }
    for (skin.rings, 0..) |*ring, i| {
        const onto = @as(i64, @intCast(i)) + ring.back;
        if (onto < 0 or onto >= skin.rings.len) return error.InvalidLooseGroundSkin;
    }
    for (skin.pieces) |*piece| {
        if (piece.first_vertex > skin.vertices.len or piece.vertex_count > skin.vertices.len - piece.first_vertex) return error.InvalidLooseGroundSkin;
        for (skin.vertices[piece.first_vertex..][0..piece.vertex_count]) |*vertex| if (vertex.onto >= piece.vertex_count) return error.InvalidLooseGroundSkin;
        for (piece.levels) |level| {
            if (level.first_index > skin.indices.len or level.index_count > skin.indices.len - level.first_index) return error.InvalidLooseGroundSkin;
            if (level.first_run > skin.runs.len or level.run_count > skin.runs.len - level.first_run or level.seam_count > level.run_count) return error.InvalidLooseGroundSkin;
            for (skin.indices[level.first_index..][0..level.index_count]) |index| if (index >= piece.vertex_count) return error.InvalidLooseGroundSkin;
        }
    }
}

test "a piece is drawn as coarse as the nearest of it allows, and those on their way are never two in a row" {
    const piece: Piece = .{ .first_vertex = 0, .vertex_count = 0, .box = .{ .min = .{ .x = 0, .y = 0, .z = 0 }, .max = .{ .x = 1.28, .y = 0.1, .z = 1.28 } }, .levels = undefined };
    try std.testing.expectEqual(0, piece.levelFrom(.{ .x = 0.5, .y = 1.6, .z = 0.5 }, false));
    try std.testing.expectEqual(0, piece.levelFrom(.{ .x = 1.28 + 5.9, .y = 0, .z = 0.5 }, false));
    try std.testing.expectEqual(1, piece.levelFrom(.{ .x = 1.28 + 6.3, .y = 0, .z = 0.5 }, false));
    try std.testing.expectEqual(level_count - 1, piece.levelFrom(.{ .x = 0, .y = 200, .z = 0 }, false));
    try std.testing.expectEqual(0, piece.levelFrom(.{ .x = 1.28 + 11.9, .y = 0, .z = 0.5 }, true));
    try std.testing.expectEqual(1, piece.levelFrom(.{ .x = 1.28 + 12.6, .y = 0, .z = 0.5 }, true));
    for (slides[0 .. slides.len - 1], slides[1..]) |before, after| try std.testing.expect(after[0] - before[1] >= 3);
}
