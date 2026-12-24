//! Cvar value types, flags, parsing, and the `Cvar` struct itself; storage
//! and lookup live in `CvarRegistry`.

const std = @import("std");

/// Cvar types the registry supports.
pub const Type = enum {
    boolean,
    integer,
    floating,
    string,
};

/// A cvar value of any type; strings are owned by the registry's arena.
pub const Value = union(Type) {
    boolean: bool,
    integer: i64,
    floating: f64,
    string: []const u8,
};

/// Where a cvar applies and how it propagates.
pub const Flag = enum {
    /// Meaningful on the dedicated server.
    server,
    /// Meaningful on the client.
    client,
    /// Sent to clients in the future network handshake; pure metadata
    /// until the netcode lands.
    replicated,
    /// Refuses runtime changes with `error.ReadOnly`; registration is the
    /// only way to give a readonly cvar its value.
    readonly,
    /// A testing aid that would be an unfair advantage: refuses values other
    /// than its default with `error.CheatsOff` while `sv_cheats` is off, and
    /// goes back to its default when `sv_cheats` is turned off.
    cheat,
};

/// A set of `Flag`s.
pub const Flags = std.EnumSet(Flag);

/// Longest string a cvar value or default may hold; the registry enforces
/// it and the config format sizes its buffers from it.
pub const max_string_len: usize = 512;

/// Runs when a cvar really changes; `old` is the previous value (its
/// string memory stays valid until the registry's `deinit`). Callbacks
/// must not add or remove callbacks on the same cvar: the list can
/// reallocate mid-dispatch.
pub const Callback = struct {
    ctx: ?*anyopaque = null,
    function: *const fn (ctx: ?*anyopaque, cvar: *const Cvar, old: Value) void,
};

/// One configuration variable: metadata, bounds, current value, default,
/// and change callbacks. Owned by `CvarRegistry`; change values only
/// through the registry.
pub const Cvar = @This();

name: []const u8,
description: []const u8,
flags: Flags,
type: Type,
/// Bounds compared in f64, so integer bounds stay exact for sane
/// magnitudes.
min: ?f64,
max: ?f64,
/// What a slider moves in; 1 for integers unless the spec says otherwise,
/// null for floats with no step, booleans, and strings.
step: ?f64,
/// A slider gives each doubling the same room, for ranges over many sizes.
logarithmic: bool,
/// A label per value of an integer cvar that runs from 0 to the last
/// label, for a menu's drop-down; empty for every other cvar.
choices: []const []const u8,
value: Value,
default: Value,
/// Whether someone chose the value, be it the default, since the start or the
/// last reset. What nobody chose follows `CvarRegistry.setDefault`.
is_chosen: bool = false,
callbacks: std.ArrayList(Callback) = .empty,
in_callback: bool = false,

/// Runs callbacks with the pre-change value. A set from inside a callback
/// still updates the value but does not dispatch again, so a self-writing
/// cvar cannot recurse - but a listener misses that follow-up change.
pub fn notify(cvar: *Cvar, old: Value) void {
    if (cvar.in_callback) return;
    cvar.in_callback = true;
    defer cvar.in_callback = false;
    for (cvar.callbacks.items) |cb| cb.function(cb.ctx, cvar, old);
}

/// Whether two values of the same type are equal; strings compare by
/// content, floats by bit pattern (so `0.0` to `-0.0` counts as a change).
pub fn valuesEqual(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .boolean => |v| v == b.boolean,
        .integer => |v| v == b.integer,
        .floating => |v| @as(u64, @bitCast(v)) == @as(u64, @bitCast(b.floating)),
        .string => |v| std.mem.eql(u8, v, b.string),
    };
}

/// Parses `text` as `ty`, rejecting malformed integers, non-finite floats,
/// and bool spellings outside `parseBool`. Returns null on any mismatch.
pub fn parseValue(ty: Type, text: []const u8) ?Value {
    switch (ty) {
        .boolean => {
            const b = parseBool(text) orelse return null;
            return .{ .boolean = b };
        },
        .integer => {
            const v = std.fmt.parseInt(i64, text, 10) catch return null;
            return .{ .integer = v };
        },
        .floating => {
            const v = std.fmt.parseFloat(f64, text) catch return null;
            if (!std.math.isFinite(v)) return null;
            return .{ .floating = v };
        },
        .string => return .{ .string = text },
    }
}

/// The f64 nearest the shortest decimal that reads back as `x`, so cvars
/// set from f32 values show `6.4` instead of the f32's exact `6.400000095367432`.
pub fn widen(x: f32) f64 {
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable; // an f32 prints in under 32 bytes
    return std.fmt.parseFloat(f64, text) catch unreachable; // `{d}` output always parses
}

/// The accepted bool spellings, case-insensitive: `1/on/yes/true` and
/// `0/off/no/false`.
pub fn parseBool(text: []const u8) ?bool {
    var buf: [8]u8 = undefined;
    if (text.len == 0 or text.len > buf.len) return null;
    for (text, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const lower = buf[0..text.len];
    for ([_][]const u8{ "1", "on", "yes", "true" }) |s| {
        if (std.mem.eql(u8, lower, s)) return true;
    }
    for ([_][]const u8{ "0", "off", "no", "false" }) |s| {
        if (std.mem.eql(u8, lower, s)) return false;
    }
    return null;
}

test "Cvar parseValue accepts documented spellings and rejects the rest" {
    try std.testing.expectEqual(true, Cvar.parseBool("TRUE"));
    try std.testing.expectEqual(true, Cvar.parseBool("On"));
    try std.testing.expectEqual(true, Cvar.parseBool("yes"));
    try std.testing.expectEqual(false, Cvar.parseBool("OFF"));
    try std.testing.expectEqual(false, Cvar.parseBool("0"));
    try std.testing.expect(Cvar.parseBool("maybe") == null);
    try std.testing.expect(Cvar.parseBool("") == null);

    try std.testing.expectEqual(@as(?i64, 128), ((Cvar.parseValue(.integer, "128") orelse unreachable).integer));
    try std.testing.expect(Cvar.parseValue(.integer, "12.5") == null);
    try std.testing.expect(Cvar.parseValue(.integer, "abc") == null);
    try std.testing.expect(Cvar.parseValue(.floating, "2.5") != null);
    try std.testing.expect(Cvar.parseValue(.floating, "nan") == null);
    try std.testing.expect(Cvar.parseValue(.floating, "inf") == null);
    try std.testing.expect(Cvar.parseValue(.floating, "-inf") == null);
    try std.testing.expectEqual(@as(?bool, true), ((Cvar.parseValue(.boolean, "1") orelse unreachable).boolean));
}

test "widen keeps an f32's short decimal" {
    try std.testing.expectEqual(0.022, widen(0.022));
    try std.testing.expectEqual(6.4, widen(6.4));
    try std.testing.expectEqual(-2.5, widen(-2.5));
}

test "Cvar valuesEqual compares strings by content" {
    try std.testing.expect(Cvar.valuesEqual(
        .{ .string = "abc" },
        .{ .string = "abc" },
    ));
    try std.testing.expect(!Cvar.valuesEqual(
        .{ .string = "abc" },
        .{ .string = "abd" },
    ));
    try std.testing.expect(Cvar.valuesEqual(.{ .integer = 3 }, .{ .integer = 3 }));
    try std.testing.expect(!Cvar.valuesEqual(.{ .integer = 3 }, .{ .floating = 3 }));
}
