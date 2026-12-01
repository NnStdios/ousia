//! `name value` config format: one entry per line, `#` comments (full
//! line, or trailing after whitespace), quoted strings with `\"`, `\\`,
//! `\n`, `\r` and `\t` escapes, no trailing newline required. Loading
//! skips unknown names and bad values with a warning so a config can
//! target a different build; saving writes every non-readonly cvar with
//! its description (non-printable bytes, including non-ASCII, become
//! spaces) as a trailing comment.

const std = @import("std");
const log = @import("log.zig");
const Cvar = @import("Cvar.zig");
const CvarRegistry = @import("CvarRegistry.zig");
const tokenizer = @import("tokenizer.zig");

/// Failure modes of `saveToString`: writing can fail, allocation can fail.
pub const SaveError = std.mem.Allocator.Error || std.Io.Writer.Error;

/// Applies every well-formed line; unknown names and bad values are
/// logged and skipped so a config can target a different build. Returns
/// the count applied.
pub fn loadFromString(reg: *CvarRegistry, text: []const u8) usize {
    var applied: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        const name_end = std.mem.indexOfAny(u8, trimmed, " \t") orelse {
            log.warn(.core, "config: no value for {s}", .{trimmed});
            continue;
        };
        const name = trimmed[0..name_end];
        const raw = std.mem.trim(u8, trimmed[name_end..], " \t");

        // Larger than any legal value, so an over-long one still parses and
        // fails in the registry with its own length error, not as a bad line.
        var buf: [2 * Cvar.max_string_len + 2]u8 = undefined;
        const value = parseValueText(raw, &buf) orelse {
            log.warn(.core, "config: bad line for {s}", .{name});
            continue;
        };
        if (reg.setFromString(name, value)) |_| {
            applied += 1;
        } else |err| switch (err) {
            error.UnknownName => log.warn(.core, "config: unknown cvar {s}", .{name}),
            else => log.warn(.core, "config: rejected value for {s}: {}", .{ name, err }),
        }
    }
    return applied;
}

/// Writes every non-readonly cvar as `name value` (readonly values live
/// only in code), with descriptions as trailing comments (non-printable
/// bytes, including non-ASCII, become spaces - lossy, but a comment never
/// breaks the line structure).
pub fn save(reg: *CvarRegistry, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (reg.list()) |cvar| {
        if (cvar.flags.contains(.readonly)) continue;
        try writeEntry(w, cvar);
    }
}

/// `save`, but only the cvars whose value differs from their default, in
/// registration order, so a changed default still reaches a saved config.
pub fn saveChanged(reg: *const CvarRegistry, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (reg.list()) |cvar| {
        if (cvar.flags.contains(.readonly) or Cvar.valuesEqual(cvar.value, cvar.default)) continue;
        try writeEntry(w, cvar);
    }
}

fn writeEntry(w: *std.Io.Writer, cvar: *const Cvar) std.Io.Writer.Error!void {
    try w.writeAll(cvar.name);
    try w.writeByte(' ');
    try writeValue(w, cvar.value);
    if (cvar.description.len > 0) {
        try w.writeAll("  # ");
        for (cvar.description) |c| {
            try w.writeByte(if (std.ascii.isPrint(c)) c else ' ');
        }
    }
    try w.writeByte('\n');
}

/// Writes `value` exactly as a config line would (`true`, `64`, `0.5`,
/// quoted string with escapes), so console output re-parses as config
/// input.
pub fn writeValue(w: *std.Io.Writer, value: Cvar.Value) std.Io.Writer.Error!void {
    switch (value) {
        .boolean => |v| try w.writeAll(if (v) "true" else "false"),
        .integer => |v| try w.print("{d}", .{v}),
        .floating => |v| try w.print("{d}", .{v}),
        .string => |v| {
            try w.writeByte('"');
            for (v) |c| switch (c) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                else => try w.writeByte(c),
            };
            try w.writeByte('"');
        },
    }
}

/// `save` into an owned string; the caller frees it with the same
/// allocator.
pub fn saveToString(reg: *CvarRegistry, allocator: std.mem.Allocator) SaveError![]u8 {
    var allocating = std.Io.Writer.Allocating.init(allocator);
    errdefer allocating.deinit();
    try save(reg, &allocating.writer);
    return allocating.toOwnedSlice();
}

/// Extracts one value: unescapes quoted strings (`\"`, `\\`, `\n`, `\r`,
/// `\t`; any other backslash stays literal) into `buf` and strips
/// trailing comments. A `#` starts a comment when it is outside quotes
/// and at the start or preceded by whitespace.
fn parseValueText(raw: []const u8, buf: []u8) ?[]const u8 {
    if (raw.len > 0 and raw[0] == '"') {
        var n: usize = 0;
        var i: usize = 1;
        while (i < raw.len) : (i += 1) {
            const c = raw[i];
            if (c == '\\' and i + 1 < raw.len) {
                if (tokenizer.unescape(raw[i + 1])) |e| {
                    if (n >= buf.len) return null;
                    buf[n] = e;
                    n += 1;
                    i += 1;
                    continue;
                }
            }
            if (c == '"') {
                const rest = std.mem.trim(u8, raw[i + 1 ..], " \t");
                if (rest.len > 0 and rest[0] != '#') return null;
                return buf[0..n];
            }
            if (n >= buf.len) return null;
            buf[n] = c;
            n += 1;
        }
        return null;
    }

    var end = raw.len;
    for (raw, 0..) |c, i| {
        if (c == '#' and (i == 0 or raw[i - 1] == ' ' or raw[i - 1] == '\t')) {
            end = i;
            break;
        }
    }
    return std.mem.trim(u8, raw[0..end], " \t");
}

test "config_file parse handles comments, blanks, quotes, and no trailing newline" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try registerFixture(&reg);

    const text = "# full-line comment\n" ++
        "\n" ++
        "sv_tick_rate 64\n" ++
        "cl_fov 100.5  # trailing comment\n" ++
        "motd \"hello  world\"\n" ++
        "sv_cheats on\n" ++
        "cl_fov abc\n" ++
        "unknown_thing 5\n" ++
        "motd\n" ++
        "sv_lan true";

    const applied = loadFromString(&reg, text);
    try std.testing.expectEqual(@as(usize, 5), applied);
    try std.testing.expectEqual(@as(i64, 64), reg.get("sv_tick_rate").?.value.integer);
    try std.testing.expectEqual(@as(f64, 100.5), reg.get("cl_fov").?.value.floating);
    try std.testing.expectEqualStrings("hello  world", reg.get("motd").?.value.string);
    try std.testing.expectEqual(true, reg.get("sv_cheats").?.value.boolean);
    try std.testing.expectEqual(true, reg.get("sv_lan").?.value.boolean);
}

test "config_file save then load round trips exactly" {
    var src = CvarRegistry.init(std.testing.allocator);
    defer src.deinit();
    try registerFixture(&src);
    try src.set("motd", .{ .string = "he said \"hi\" #1" });
    try src.set("cl_fov", .{ .floating = 0.1 });
    try src.set("sv_cheats", .{ .boolean = true });
    try src.set("sv_tick_rate", .{ .integer = 256 });

    const text = try saveToString(&src, std.testing.allocator);
    defer std.testing.allocator.free(text);

    var dst = CvarRegistry.init(std.testing.allocator);
    defer dst.deinit();
    try registerFixture(&dst);
    const applied = loadFromString(&dst, text);
    try std.testing.expectEqual(@as(usize, 5), applied);

    try std.testing.expectEqual(@as(i64, 256), dst.get("sv_tick_rate").?.value.integer);
    try std.testing.expectEqualStrings("he said \"hi\" #1", dst.get("motd").?.value.string);
    try std.testing.expectEqual(true, dst.get("sv_cheats").?.value.boolean);
    try std.testing.expectEqual(
        @as(u64, @bitCast(src.get("cl_fov").?.value.floating)),
        @as(u64, @bitCast(dst.get("cl_fov").?.value.floating)),
    );
}

test "config_file round trips tricky float bit patterns" {
    var src = CvarRegistry.init(std.testing.allocator);
    defer src.deinit();
    _ = try src.register(.{ .name = "f", .default = .{ .floating = 0.0 } });

    const cases = [_]f64{
        0.1,
        1e300,
        1e-300,
        -0.0,
        std.math.floatTrueMin(f64),
        std.math.floatMax(f64),
    };
    for (cases) |v| {
        try src.set("f", .{ .floating = v });
        const text = try saveToString(&src, std.testing.allocator);
        defer std.testing.allocator.free(text);

        var dst = CvarRegistry.init(std.testing.allocator);
        defer dst.deinit();
        _ = try dst.register(.{ .name = "f", .default = .{ .floating = 0.0 } });
        _ = loadFromString(&dst, text);
        try std.testing.expectEqual(
            @as(u64, @bitCast(v)),
            @as(u64, @bitCast(dst.get("f").?.value.floating)),
        );
    }
}

test "config_file escapes newlines so strings cannot inject entries" {
    var src = CvarRegistry.init(std.testing.allocator);
    defer src.deinit();
    _ = try src.register(.{
        .name = "motd",
        .default = .{ .string = "" },
        .description = "line one\nline two",
    });
    try src.set("motd", .{ .string = "x\nsv_cheats on\rc\td\"e\\f" });

    const text = try saveToString(&src, std.testing.allocator);
    defer std.testing.allocator.free(text);

    var dst = CvarRegistry.init(std.testing.allocator);
    defer dst.deinit();
    _ = try dst.register(.{ .name = "motd", .default = .{ .string = "" } });
    _ = try dst.register(.{ .name = "sv_cheats", .default = .{ .boolean = false } });
    const applied = loadFromString(&dst, text);
    try std.testing.expectEqual(@as(usize, 1), applied);
    try std.testing.expectEqualStrings("x\nsv_cheats on\rc\td\"e\\f", dst.get("motd").?.value.string);
    try std.testing.expectEqual(false, dst.get("sv_cheats").?.value.boolean);
}

test "config_file save skips readonly cvars" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();
    _ = try reg.register(.{ .name = "normal", .default = .{ .integer = 1 } });
    _ = try reg.register(.{
        .name = "locked",
        .default = .{ .integer = 2 },
        .flags = Cvar.Flags.initMany(&.{.readonly}),
    });

    const text = try saveToString(&reg, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "locked") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "normal") != null);
}

test "config_file save format is stable" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();
    _ = try reg.register(.{ .name = "b", .default = .{ .boolean = true } });
    _ = try reg.register(.{ .name = "s", .default = .{ .string = "a\"b\\c" } });
    const text = try saveToString(&reg, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("b true\ns \"a\\\"b\\\\c\"\n", text);
}

test "config_file saveChanged writes only cvars off their default, in registration order" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try registerFixture(&reg);
    try reg.set("sv_lan", .{ .boolean = true });
    try reg.set("sv_tick_rate", .{ .integer = 64 });
    try reg.set("cl_fov", .{ .floating = 100 });
    try reg.set("cl_fov", .{ .floating = 90 });

    var allocating = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer allocating.deinit();
    try saveChanged(&reg, &allocating.writer);
    try std.testing.expectEqualStrings("sv_tick_rate 64\nsv_lan true\n", allocating.written());
}

fn registerFixture(reg: *CvarRegistry) !void {
    _ = try reg.register(.{ .name = "sv_tick_rate", .default = .{ .integer = 128 }, .min = 1 });
    _ = try reg.register(.{ .name = "cl_fov", .default = .{ .floating = 90.0 } });
    _ = try reg.register(.{ .name = "motd", .default = .{ .string = "" } });
    _ = try reg.register(.{ .name = "sv_cheats", .default = .{ .boolean = false } });
    _ = try reg.register(.{ .name = "sv_lan", .default = .{ .boolean = false } });
}
