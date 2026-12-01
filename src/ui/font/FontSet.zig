//! The faces text can draw with, in fallback order: a codepoint missing
//! from a style's face is looked for in the other faces, first added first.

const std = @import("std");
const FontFace = @import("FontFace.zig");

/// Owns only its list; the faces belong to the caller and must outlive it.
/// Free with `deinit`. Main thread only.
pub const FontSet = @This();

/// A face added with `add`.
pub const FaceId = enum(u16) { _ };

gpa: std.mem.Allocator,
faces: std.ArrayList(*FontFace) = .empty,

/// An empty set.
pub fn init(gpa: std.mem.Allocator) FontSet {
    return .{ .gpa = gpa };
}

/// Frees the list, not the faces.
pub fn deinit(fonts: *FontSet) void {
    fonts.faces.deinit(fonts.gpa);
}

/// Adds `face` at the end of the fallback order.
pub fn add(fonts: *FontSet, face: *FontFace) std.mem.Allocator.Error!FaceId {
    try fonts.faces.append(fonts.gpa, face);
    return @fromBackingInt(@intCast(fonts.faces.items.len - 1));
}

/// The face added as `id`.
pub fn get(fonts: *const FontSet, id: FaceId) *FontFace {
    return fonts.faces.items[@backingInt(id)];
}

/// How many faces have been added; ids run from 0 to `count() - 1`.
pub fn count(fonts: *const FontSet) u16 {
    return @intCast(fonts.faces.items.len);
}
