//! The surface of loose ground as closed meshes, one for each sheet in which a floor ends: its top, and rows of corners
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
/// By sheet, ascending.
pieces: []const Piece,

/// Pieces of an edge that are drawn as one, at most. Must match `skin_run` in `shaders/loose_ground_draw.slang`.
pub const run_quads = 8;

/// A corner of the top. Must match `SkinVertex` in `shaders/loose_ground.slang`.
pub const Vertex = extern struct {
    /// On the floor, world m.
    at: [3]f32,
    /// How far off the edges are where that drops, m, smoothly where there are several.
    away: f16,
    /// How far it drops there, m.
    drop: f16,
    /// Which way `away` grows, along x and z, 127 for as much as one goes.
    toward: [2]i8,
    /// How the floor rises, along x and z, 127 for `slope_most`.
    slope: [2]i8,
    /// How much of what `away` and `drop` say is about gaps that it closes, 255 for all.
    gap: u8,
    padding: [3]u8 = @splat(0),

    pub const slope_most = 1.5;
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

    pub const gap_most = 0.1;
    pub const seam = 255;
};

/// Consecutive rings. Must match `SkinRun` in `shaders/loose_ground.slang`.
pub const Run = extern struct {
    sheet: u32,
    first: u32,
    /// At most `run_quads` + 1.
    count: u32,
};

/// All of a sheet.
pub const Piece = struct {
    sheet: u32,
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
    for (skin.runs) |run| {
        if (run.count < 2 or run.count > run_quads + 1 or run.sheet >= sheet_count) return error.InvalidLooseGroundSkin;
        if (run.first > skin.rings.len or run.count > skin.rings.len - run.first) return error.InvalidLooseGroundSkin;
    }
    var before: ?u32 = null;
    for (skin.pieces) |piece| {
        if (piece.sheet >= sheet_count or (before != null and piece.sheet <= before.?)) return error.InvalidLooseGroundSkin;
        before = piece.sheet;
        if (piece.first_index > skin.indices.len or piece.index_count > skin.indices.len - piece.first_index) return error.InvalidLooseGroundSkin;
        if (piece.first_run > skin.runs.len or piece.run_count > skin.runs.len - piece.first_run) return error.InvalidLooseGroundSkin;
        if (piece.first_vertex > skin.vertices.len) return error.InvalidLooseGroundSkin;
        for (skin.indices[piece.first_index..][0..piece.index_count]) |index| if (index >= skin.vertices.len - piece.first_vertex) return error.InvalidLooseGroundSkin;
    }
}
