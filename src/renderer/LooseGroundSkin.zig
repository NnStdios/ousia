//! The surface of loose ground as closed meshes, one for each sheet in which a floor ends, or for several there that it joins: its top, and rows of corners
//! that go round each edge from there and in under it. Made once by `LooseGroundSkinMaker`, for any depth: how high it
//! lies and how far it stands out is worked out as it is drawn, from what each corner knows of the edges near it.

const std = @import("std");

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
        sheet: u24,
    },
    /// As `toward`, away from the gap.
    from_gap: [2]i8 = @splat(0),
    padding: [2]u8 = @splat(0),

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

    pub const slope_most = 1.5;
    /// m.
    pub const gap_reach = 0.1;
};

/// A corner of the top that lies on an edge. Must match `SkinRing` in `shaders/loose_ground.slang`.
pub const Ring = extern struct {
    vertex: Vertex,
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
    padding: u8 = 0,

    pub const over_most = 1.0;
    pub const gap_most = 0.2;
    pub const seam = 255;
};

/// Consecutive rings. Must match `SkinRun` in `shaders/loose_ground.slang`.
pub const Run = extern struct {
    first: u32,
    /// At most `run_quads` + 1.
    count: u32,
};

pub const Piece = struct {
    first_vertex: u32,
    first_index: u32,
    index_count: u32,
    first_run: u32,
    run_count: u32,
};

pub const Error = error{InvalidLooseGroundSkin};

/// Finds one whose numbers do not fit each other or a ground of `sheet_count` sheets: what is read through those stops
/// the graphics card.
pub fn validate(skin: *const LooseGroundSkin, sheet_count: usize) Error!void {
    for (skin.vertices) |*vertex| if (vertex.of.sheet >= sheet_count) return error.InvalidLooseGroundSkin;
    for (skin.rings) |*ring| if (ring.vertex.of.sheet >= sheet_count) return error.InvalidLooseGroundSkin;
    if (skin.by_sheet.len != sheet_count) return error.InvalidLooseGroundSkin;
    for (skin.by_sheet) |number| if (number != none and number >= skin.pieces.len) return error.InvalidLooseGroundSkin;
    for (skin.runs) |run| {
        if (run.count < 2 or run.count > run_quads + 1) return error.InvalidLooseGroundSkin;
        if (run.first > skin.rings.len or run.count > skin.rings.len - run.first) return error.InvalidLooseGroundSkin;
    }
    for (skin.pieces) |piece| {
        if (piece.first_index > skin.indices.len or piece.index_count > skin.indices.len - piece.first_index) return error.InvalidLooseGroundSkin;
        if (piece.first_run > skin.runs.len or piece.run_count > skin.runs.len - piece.first_run) return error.InvalidLooseGroundSkin;
        if (piece.first_vertex > skin.vertices.len) return error.InvalidLooseGroundSkin;
        for (skin.indices[piece.first_index..][0..piece.index_count]) |index| if (index >= skin.vertices.len - piece.first_vertex) return error.InvalidLooseGroundSkin;
    }
}
