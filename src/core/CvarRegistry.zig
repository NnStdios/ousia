//! Registry of typed configuration variables: validation, change
//! callbacks, environment overrides. The `name value` config file
//! format lives in `config_file.zig`.

const std = @import("std");
const log = @import("log.zig");
const Cvar = @import("Cvar.zig");

/// Owns every registered cvar; names, descriptions, string values, and
/// callbacks live in an internal arena freed by `deinit`.
pub const CvarRegistry = @This();

pub const Error = error{
    DuplicateName,
    InvalidName,
    InvalidValue,
    OutOfMemory,
    OutOfRange,
    ReadOnly,
    /// A `cheat` cvar was set away from its default while `sv_cheats` is off.
    CheatsOff,
    UnknownName,
};

/// Everything `register` needs; `default` fixes the cvar's type.
pub const Spec = struct {
    name: []const u8,
    description: []const u8 = "",
    flags: Cvar.Flags = .empty,
    default: Cvar.Value,
    min: ?f64 = null,
    max: ?f64 = null,
    /// What a menu's slider moves in; must be positive, and whole for an
    /// integer cvar. Integers default to 1.
    step: ?f64 = null,
    /// A menu's slider gives each doubling the same room, for ranges over many
    /// sizes; needs a `min`, a `max`, and a step.
    logarithmic: bool = false,
    /// A label per value, for an integer cvar whose `min` is 0 and whose
    /// `max` is the last label's index; must outlive `register`.
    choices: []const []const u8 = &.{},
};

allocator: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
cvars: std.StringArrayHashMapUnmanaged(*Cvar) = .empty,

/// Starts an empty registry.
pub fn init(allocator: std.mem.Allocator) CvarRegistry {
    return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
}

/// Frees the registry and every cvar in it; all cvar pointers die here.
pub fn deinit(reg: *CvarRegistry) void {
    reg.cvars.deinit(reg.allocator);
    reg.arena.deinit();
}

/// Finds a cvar by exact name; read-only, so values change only through
/// the registry.
pub fn get(reg: *const CvarRegistry, name: []const u8) ?*const Cvar {
    return reg.cvars.get(name);
}

/// The value of a boolean cvar, which must be registered.
pub fn boolean(reg: *const CvarRegistry, name: []const u8) bool {
    return reg.get(name).?.value.boolean;
}

/// The value of an integer cvar, which must be registered.
pub fn integer(reg: *const CvarRegistry, name: []const u8) i64 {
    return reg.get(name).?.value.integer;
}

fn getMutable(reg: *CvarRegistry, name: []const u8) ?*Cvar {
    return reg.cvars.get(name);
}

/// Registers `callback` on the named cvar's real changes.
pub fn addCallback(reg: *CvarRegistry, name: []const u8, callback: Cvar.Callback) Error!void {
    const cvar = reg.getMutable(name) orelse return error.UnknownName;
    try cvar.callbacks.append(reg.arena.allocator(), callback);
}

/// Registers the engine's own cvars (`sv_tick_rate`, `sv_cheats`, ...).
/// Call once at startup; the definitions live here so the server and its
/// tests cannot drift apart.
pub fn registerEngineCvars(reg: *CvarRegistry) Error!void {
    _ = try reg.register(.{
        .name = "sv_tick_rate",
        .description = "Simulation ticks per second",
        .flags = Cvar.Flags.initMany(&.{ .server, .replicated }),
        .default = .{ .integer = 128 },
        .min = 1,
        .max = 1000,
    });
    _ = try reg.register(.{
        .name = cheats_name,
        .description = "Allow cheat cvars, such as the fake network ones, to leave their defaults",
        .flags = Cvar.Flags.initMany(&.{ .server, .replicated }),
        .default = .{ .boolean = false },
    });
}

/// The cvar that unlocks every `cheat` cvar.
pub const cheats_name = "sv_cheats";

/// Whether `cheat` cvars may leave their defaults: `sv_cheats` is
/// registered and on.
pub fn cheatsAllowed(reg: *const CvarRegistry) bool {
    const cheats = reg.get(cheats_name) orelse return false;
    return cheats.value == .boolean and cheats.value.boolean;
}

/// Registers a cvar; duplicate or invalid names (empty, or outside
/// `[a-zA-Z0-9_]`) are errors, and so are specs whose bounds do not fit
/// their type or default.
pub fn register(reg: *CvarRegistry, spec: Spec) Error!*const Cvar {
    if (spec.name.len == 0) return error.InvalidName;
    for (spec.name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidName;
    }
    try validateSpec(&spec);
    if (reg.cvars.contains(spec.name)) return error.DuplicateName;

    const a = reg.arena.allocator();
    const cvar = try a.create(Cvar);
    cvar.* = .{
        .name = try a.dupe(u8, spec.name),
        .description = try a.dupe(u8, spec.description),
        .flags = spec.flags,
        .type = std.meta.activeTag(spec.default),
        .min = spec.min,
        .max = spec.max,
        .step = spec.step orelse if (spec.default == .integer) 1 else null,
        .logarithmic = spec.logarithmic,
        .choices = try dupeLabels(a, spec.choices),
        .value = try dupeValue(a, spec.default),
        .default = try dupeValue(a, spec.default),
    };
    try reg.cvars.put(reg.allocator, cvar.name, cvar);
    return cvar;
}

/// Every cvar, in the order they were registered.
pub fn list(reg: *const CvarRegistry) []const *const Cvar {
    return reg.cvars.values();
}

/// Puts the named cvar back to its default, running callbacks as for any
/// change; a cvar already at its default, readonly ones included, is left alone.
pub fn reset(reg: *CvarRegistry, name: []const u8) Error!void {
    const cvar = reg.getMutable(name) orelse return error.UnknownName;
    if (Cvar.valuesEqual(cvar.value, cvar.default)) {
        cvar.is_chosen = false;
        return;
    }
    try reg.setCvar(cvar, cvar.default);
    cvar.is_chosen = false;
}

/// Gives the named cvar another default until the registry goes, as a map
/// may for what it shows; its value follows unless someone chose one. As a
/// value at its default is not saved, neither is this. Takes the same text
/// and refuses the same values as `setFromString`.
pub fn setDefault(reg: *CvarRegistry, name: []const u8, text: []const u8) Error!void {
    const cvar = reg.getMutable(name) orelse return error.UnknownName;
    const new = Cvar.parseValue(cvar.type, text) orelse return error.InvalidValue;
    try reg.check(cvar, new);
    cvar.default = try dupeValue(reg.arena.allocator(), new);
    if (!cvar.is_chosen) try reg.setCvar(cvar, cvar.default);
}

/// Sets by name with full validation; leaves the old value untouched on
/// any error and fires callbacks only on a real change. String sets copy
/// into the arena, so repeated sets grow it until `deinit` - fine at
/// config rate, not for per-tick churn.
pub fn set(reg: *CvarRegistry, name: []const u8, new: Cvar.Value) Error!void {
    const cvar = reg.getMutable(name) orelse return error.UnknownName;
    try reg.setCvar(cvar, new);
    cvar.is_chosen = true;
}

/// Sets from text (`"64"`, `"on"`, `"0.5"`, plain strings): the config
/// file and environment path. Malformed values are `InvalidValue`.
pub fn setFromString(reg: *CvarRegistry, name: []const u8, text: []const u8) Error!void {
    const cvar = reg.getMutable(name) orelse return error.UnknownName;
    const value = Cvar.parseValue(cvar.type, text) orelse return error.InvalidValue;
    try reg.setCvar(cvar, value);
    cvar.is_chosen = true;
}

/// Applies `<prefix><UPPERCASED NAME>` overrides (`prefix` is the game's own,
/// such as `GAME_`) from anything with a `get(name) []const u8` lookup (e.g. `std.process.Environ.Map`).
/// Environment beats the config file, so call this after loading config.
/// Applied values become the current value, so a later
/// `config_file.save` persists them. Bad values are logged and skipped,
/// never fatal; returns the count applied.
pub fn applyEnvMap(reg: *CvarRegistry, env: anytype, prefix: []const u8) usize {
    var applied: usize = 0;
    var buf: [256]u8 = undefined;
    var it = reg.cvars.iterator();
    while (it.next()) |entry| {
        const cvar = entry.value_ptr.*;
        if (prefix.len + cvar.name.len > buf.len) continue;
        @memcpy(buf[0..prefix.len], prefix);
        for (cvar.name, 0..) |c, i| buf[prefix.len + i] = std.ascii.toUpper(c);
        const env_name = buf[0 .. prefix.len + cvar.name.len];

        const raw = env.get(env_name) orelse continue;
        reg.setFromString(cvar.name, raw) catch |err| {
            log.warn(.core, "cvar: ignoring {s}={s}: {}", .{ env_name, raw, err });
            continue;
        };
        applied += 1;
    }
    return applied;
}

/// Whether `cvar` may take `new`.
fn check(reg: *const CvarRegistry, cvar: *const Cvar, new: Cvar.Value) Error!void {
    if (std.meta.activeTag(new) != cvar.type) return error.InvalidValue;
    if (cvar.flags.contains(.readonly)) return error.ReadOnly;
    if (cvar.flags.contains(.cheat) and !reg.cheatsAllowed() and !Cvar.valuesEqual(new, cvar.default)) {
        return error.CheatsOff;
    }

    switch (new) {
        .floating => |v| {
            if (!std.math.isFinite(v)) return error.InvalidValue;
            if (cvar.min) |m| if (v < m) return error.OutOfRange;
            if (cvar.max) |m| if (v > m) return error.OutOfRange;
        },
        .integer => |v| {
            const f: f64 = @floatFromInt(v);
            if (cvar.min) |m| if (f < m) return error.OutOfRange;
            if (cvar.max) |m| if (f > m) return error.OutOfRange;
        },
        .string => |v| if (v.len > Cvar.max_string_len) return error.InvalidValue,
        .boolean => {},
    }
}

fn setCvar(reg: *CvarRegistry, cvar: *Cvar, new: Cvar.Value) Error!void {
    try reg.check(cvar, new);
    if (Cvar.valuesEqual(cvar.value, new)) return;
    const old = cvar.value;
    cvar.value = try dupeValue(reg.arena.allocator(), new);
    cvar.notify(old);
    if (std.mem.eql(u8, cvar.name, cheats_name) and !reg.cheatsAllowed()) try reg.resetCheats();
}

fn resetCheats(reg: *CvarRegistry) Error!void {
    for (reg.cvars.values()) |cvar| {
        if (cvar.flags.contains(.cheat)) try reg.reset(cvar.name);
    }
}

fn validateSpec(spec: *const Spec) Error!void {
    // A NaN bound compares false against everything, silently unbounding the cvar.
    if (spec.min) |m| if (!std.math.isFinite(m)) return error.InvalidValue;
    if (spec.max) |m| if (!std.math.isFinite(m)) return error.InvalidValue;
    if (spec.min != null and spec.max != null and spec.min.? > spec.max.?) return error.InvalidValue;
    switch (spec.default) {
        .floating => |v| {
            if (!std.math.isFinite(v)) return error.InvalidValue;
            if (spec.min) |m| if (v < m) return error.OutOfRange;
            if (spec.max) |m| if (v > m) return error.OutOfRange;
        },
        .integer => |v| {
            const f: f64 = @floatFromInt(v);
            if (spec.min) |m| if (f < m) return error.OutOfRange;
            if (spec.max) |m| if (f > m) return error.OutOfRange;
        },
        .string => |v| {
            if (spec.min != null or spec.max != null) return error.InvalidValue;
            if (v.len > Cvar.max_string_len) return error.InvalidValue;
        },
        .boolean => {
            if (spec.min != null or spec.max != null) return error.InvalidValue;
        },
    }
    try validateStep(spec);
    try validateChoices(spec);
}

fn validateStep(spec: *const Spec) Error!void {
    if (spec.logarithmic) {
        if (spec.min == null or spec.max == null) return error.InvalidValue;
        if (spec.step == null and spec.default != .integer) return error.InvalidValue;
    }
    const step = spec.step orelse return;
    if (!std.math.isFinite(step) or step <= 0) return error.InvalidValue;
    switch (spec.default) {
        .integer => if (@floor(step) != step) return error.InvalidValue,
        .floating => {},
        .boolean, .string => return error.InvalidValue,
    }
}

fn validateChoices(spec: *const Spec) Error!void {
    if (spec.choices.len == 0) return;
    if (spec.default != .integer) return error.InvalidValue;
    const last: f64 = @floatFromInt(spec.choices.len - 1);
    if (spec.min != 0 or spec.max != last) return error.InvalidValue;
}

fn dupeLabels(a: std.mem.Allocator, labels: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
    const copies = try a.alloc([]const u8, labels.len);
    for (copies, labels) |*copy, label| copy.* = try a.dupe(u8, label);
    return copies;
}

fn dupeValue(a: std.mem.Allocator, v: Cvar.Value) std.mem.Allocator.Error!Cvar.Value {
    return switch (v) {
        .string => |s| .{ .string = try a.dupe(u8, s) },
        else => v,
    };
}

test "CvarRegistry register validates names and rejects duplicates" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    _ = try reg.register(.{ .name = "sv_tick_rate", .default = .{ .integer = 128 } });
    try std.testing.expectError(error.DuplicateName, reg.register(.{ .name = "sv_tick_rate", .default = .{ .integer = 64 } }));
    try std.testing.expectError(error.InvalidName, reg.register(.{ .name = "", .default = .{ .integer = 1 } }));
    try std.testing.expectError(error.InvalidName, reg.register(.{ .name = "bad name", .default = .{ .integer = 1 } }));
}

test "CvarRegistry registerEngineCvars owns the sv_tick_rate definition" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.registerEngineCvars();
    const cvar = reg.get("sv_tick_rate") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 128), cvar.value.integer);
    try std.testing.expect(cvar.flags.contains(.replicated));
    try std.testing.expect(!cvar.flags.contains(.readonly));
    try std.testing.expectError(error.OutOfRange, reg.set("sv_tick_rate", .{ .integer = 0 }));
    try std.testing.expectError(error.OutOfRange, reg.set("sv_tick_rate", .{ .integer = 1001 }));
    try std.testing.expectError(error.InvalidValue, reg.setFromString("sv_tick_rate", "abc"));
    try std.testing.expectEqual(@as(i64, 128), cvar.value.integer);
    try reg.setFromString("sv_tick_rate", "64");
    try std.testing.expectEqual(@as(i64, 64), cvar.value.integer);
    try std.testing.expectError(error.UnknownName, reg.setFromString("nope", "1"));
}

test "CvarRegistry register validates the spec" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try std.testing.expectError(error.OutOfRange, reg.register(.{ .name = "a", .default = .{ .integer = 0 }, .min = 1 }));
    try std.testing.expectError(error.OutOfRange, reg.register(.{ .name = "a", .default = .{ .floating = 2.0 }, .max = 1.0 }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .integer = 1 }, .min = 5, .max = 2 }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .floating = std.math.nan(f64) } }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .floating = std.math.inf(f64) } }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .boolean = true }, .min = 0 }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .string = "s" }, .max = 10 }));
    const too_long = try std.testing.allocator.alloc(u8, Cvar.max_string_len + 1);
    defer std.testing.allocator.free(too_long);
    @memset(too_long, 'x');
    try std.testing.expectError(error.InvalidValue, reg.register(.{
        .name = "a",
        .default = .{ .string = too_long },
    }));
    const ok = try reg.register(.{ .name = "a", .default = .{ .integer = 3 }, .min = 1, .max = 5 });
    try std.testing.expectEqual(@as(i64, 3), ok.value.integer);
}

test "CvarRegistry rejects non-finite bounds" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try std.testing.expectError(error.InvalidValue, reg.register(.{
        .name = "a",
        .default = .{ .floating = 1.0 },
        .min = std.math.nan(f64),
    }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{
        .name = "a",
        .default = .{ .floating = 1.0 },
        .max = std.math.inf(f64),
    }));
}

test "CvarRegistry readonly cvars take their value at registration" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    const cvar = try reg.register(.{
        .name = "version",
        .default = .{ .integer = 3 },
        .flags = Cvar.Flags.initMany(&.{.readonly}),
    });
    try std.testing.expectEqual(@as(i64, 3), cvar.value.integer);
    try std.testing.expectError(error.ReadOnly, reg.set("version", .{ .integer = 4 }));
    try std.testing.expectEqual(@as(i64, 3), cvar.value.integer);
}

test "CvarRegistry string values are owned copies" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    var name: [16]u8 = undefined;
    @memcpy(name[0..4], "name");
    var default_buf: [8]u8 = undefined;
    @memcpy(default_buf[0..5], "first");
    _ = try reg.register(.{ .name = name[0..4], .default = .{ .string = default_buf[0..5] } });

    var set_buf: [8]u8 = undefined;
    @memcpy(set_buf[0..6], "second");
    try reg.set("name", .{ .string = set_buf[0..6] });

    @memset(&name, 'x');
    @memset(&default_buf, 'x');
    @memset(&set_buf, 'x');
    try std.testing.expectEqualStrings("second", reg.get("name").?.value.string);
}

test "CvarRegistry string sets cap at max_string_len" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    _ = try reg.register(.{ .name = "s", .default = .{ .string = "" } });

    const fits = try std.testing.allocator.alloc(u8, Cvar.max_string_len);
    defer std.testing.allocator.free(fits);
    @memset(fits, 'y');
    try reg.set("s", .{ .string = fits });
    try std.testing.expectEqual(@as(usize, Cvar.max_string_len), reg.get("s").?.value.string.len);

    const too_long = try std.testing.allocator.alloc(u8, Cvar.max_string_len + 1);
    defer std.testing.allocator.free(too_long);
    @memset(too_long, 'z');
    try std.testing.expectError(error.InvalidValue, reg.set("s", .{ .string = too_long }));
    try std.testing.expectEqual(@as(usize, Cvar.max_string_len), reg.get("s").?.value.string.len);
}

test "CvarRegistry failed sets leave the old value" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    _ = try reg.register(.{ .name = "f", .default = .{ .floating = 1.5 }, .min = 0, .max = 10 });
    try std.testing.expectError(error.OutOfRange, reg.set("f", .{ .floating = 11.0 }));
    try std.testing.expectError(error.InvalidValue, reg.set("f", .{ .floating = std.math.nan(f64) }));
    try std.testing.expectError(error.InvalidValue, reg.set("f", .{ .floating = std.math.inf(f64) }));
    try std.testing.expectError(error.InvalidValue, reg.setFromString("f", "nan"));
    try std.testing.expectError(error.InvalidValue, reg.set("f", .{ .integer = 3 }));
    try std.testing.expectEqual(@as(f64, 1.5), reg.get("f").?.value.floating);
}

test "CvarRegistry readonly refuses sets" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    const cvar = try reg.register(.{
        .name = "locked",
        .default = .{ .boolean = true },
        .flags = Cvar.Flags.initMany(&.{.readonly}),
    });
    try std.testing.expectError(error.ReadOnly, reg.set("locked", .{ .boolean = false }));
    try std.testing.expectEqual(true, cvar.value.boolean);
}

test "CvarRegistry callbacks fire only on real change" {
    const Fixture = struct {
        var calls: usize = 0;
        fn onChanged(_: ?*anyopaque, _: *const Cvar, _: Cvar.Value) void {
            calls += 1;
        }
    };
    Fixture.calls = 0;

    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    _ = try reg.register(.{ .name = "n", .default = .{ .integer = 1 }, .min = 0, .max = 10 });
    try reg.addCallback("n", .{ .function = Fixture.onChanged });

    try reg.set("n", .{ .integer = 2 });
    try std.testing.expectEqual(@as(usize, 1), Fixture.calls);

    try reg.set("n", .{ .integer = 2 });
    try std.testing.expectEqual(@as(usize, 1), Fixture.calls);

    try std.testing.expectError(error.OutOfRange, reg.set("n", .{ .integer = 99 }));
    try std.testing.expectEqual(@as(usize, 1), Fixture.calls);
}

test "CvarRegistry re-entrant set from a callback does not recurse" {
    const Fixture = struct {
        var calls: usize = 0;
        fn onChanged(ctx: ?*anyopaque, cvar: *const Cvar, _: Cvar.Value) void {
            const reg: *CvarRegistry = @ptrCast(@alignCast(ctx.?));
            calls += 1;
            if (calls == 1) reg.set(cvar.name, .{ .integer = 42 }) catch unreachable;
        }
    };
    Fixture.calls = 0;

    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    const cvar = try reg.register(.{ .name = "r", .default = .{ .integer = 1 } });
    try reg.addCallback("r", .{ .ctx = &reg, .function = Fixture.onChanged });

    try reg.set("r", .{ .integer = 2 });
    try std.testing.expectEqual(@as(usize, 1), Fixture.calls);
    try std.testing.expectEqual(@as(i64, 42), cvar.value.integer);
}

test "CvarRegistry applyEnvMap overrides values and reports bad ones" {
    const FakeEnv = struct {
        pairs: []const [2][]const u8,
        fn get(self: @This(), key: []const u8) ?[]const u8 {
            for (self.pairs) |p| if (std.mem.eql(u8, key, p[0])) return p[1];
            return null;
        }
    };

    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();

    _ = try reg.register(.{ .name = "sv_tick_rate", .default = .{ .integer = 128 }, .min = 1 });
    _ = try reg.register(.{ .name = "motd", .default = .{ .string = "hi" } });

    try reg.setFromString("motd", "from config");
    const applied = reg.applyEnvMap(FakeEnv{ .pairs = &.{
        .{ "GAME_SV_TICK_RATE", "64" },
        .{ "GAME_MOTD", "from env" },
        .{ "GAME_UNREGISTERED", "1" },
    } }, "GAME_");
    try std.testing.expectEqual(@as(usize, 2), applied);
    try std.testing.expectEqual(@as(i64, 64), reg.get("sv_tick_rate").?.value.integer);
    try std.testing.expectEqualStrings("from env", reg.get("motd").?.value.string);

    const applied_bad = reg.applyEnvMap(FakeEnv{ .pairs = &.{
        .{ "GAME_SV_TICK_RATE", "not a number" },
    } }, "GAME_");
    try std.testing.expectEqual(@as(usize, 0), reg.applyEnvMap(FakeEnv{ .pairs = &.{
        .{ "GAME_SV_TICK_RATE", "32" },
    } }, "OTHER_GAME_"));
    try std.testing.expectEqual(@as(usize, 0), applied_bad);
    try std.testing.expectEqual(@as(i64, 64), reg.get("sv_tick_rate").?.value.integer);
}

test "CvarRegistry refuses choices that disagree with the range, and bad steps" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();
    const labels: []const []const u8 = &.{ "off", "low", "high" };
    const mode = try reg.register(.{ .name = "mode", .default = .{ .integer = 1 }, .min = 0, .max = 2, .choices = labels });
    try std.testing.expectEqualStrings("high", mode.choices[2]);
    try std.testing.expectEqual(1, mode.step);

    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .integer = 1 }, .min = 0, .max = 3, .choices = labels }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .integer = 1 }, .min = 1, .max = 2, .choices = labels }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .integer = 1 }, .choices = labels }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .floating = 1 }, .min = 0, .max = 2, .choices = labels }));

    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .integer = 1 }, .step = 0.5 }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .floating = 1 }, .step = 0 }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .boolean = true }, .step = 1 }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .integer = 1 }, .logarithmic = true }));
    try std.testing.expectError(error.InvalidValue, reg.register(.{ .name = "a", .default = .{ .floating = 1 }, .min = 0, .max = 2, .logarithmic = true }));
    const fine = try reg.register(.{ .name = "fine", .default = .{ .floating = 1 }, .step = 0.25 });
    try std.testing.expectEqual(0.25, fine.step);
    try std.testing.expectEqual(null, (try reg.register(.{ .name = "free", .default = .{ .floating = 1 } })).step);
}

test "CvarRegistry reset restores the default and runs callbacks" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();
    _ = try reg.register(.{ .name = "name", .default = .{ .string = "player" } });
    var calls: u32 = 0;
    try reg.addCallback("name", .{ .ctx = &calls, .function = struct {
        fn count(ctx: ?*anyopaque, _: *const Cvar, _: Cvar.Value) void {
            const counter: *u32 = @ptrCast(@alignCast(ctx.?));
            counter.* += 1;
        }
    }.count });

    try reg.setFromString("name", "someone");
    try reg.reset("name");
    try std.testing.expectEqualStrings("player", reg.get("name").?.value.string);
    try std.testing.expectEqual(2, calls);
    try reg.reset("name");
    try std.testing.expectEqual(2, calls);

    _ = try reg.register(.{ .name = "locked", .flags = .initOne(.readonly), .default = .{ .integer = 3 } });
    try reg.reset("locked");
    try std.testing.expectError(error.UnknownName, reg.reset("nope"));
}

test "CvarRegistry lists cvars in registration order" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();
    const names = [_][]const u8{ "zeta", "alpha", "mid", "beta" };
    for (names) |name| _ = try reg.register(.{ .name = name, .default = .{ .integer = 0 } });
    const cvars = reg.list();
    try std.testing.expectEqual(names.len, cvars.len);
    for (names, cvars) |name, cvar| try std.testing.expectEqualStrings(name, cvar.name);
}

test "cheat cvars stay at their defaults until sv_cheats is on, and go back when it is turned off" {
    var reg = CvarRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try reg.registerEngineCvars();
    _ = try reg.register(.{ .name = "fake_loss", .flags = .initOne(.cheat), .default = .{ .floating = 0 }, .min = 0, .max = 1 });

    try std.testing.expectError(error.CheatsOff, reg.setFromString("fake_loss", "0.5"));
    try reg.set("fake_loss", .{ .floating = 0 });
    try reg.setFromString(cheats_name, "1");
    try reg.setFromString("fake_loss", "0.5");
    try std.testing.expectEqual(0.5, reg.get("fake_loss").?.value.floating);

    try reg.setFromString(cheats_name, "0");
    try std.testing.expectEqual(0, reg.get("fake_loss").?.value.floating);
    try std.testing.expectError(error.CheatsOff, reg.setFromString("fake_loss", "0.5"));
}

test "another default moves a value nobody chose, and a reset goes to it" {
    var reg: CvarRegistry = .init(std.testing.allocator);
    defer reg.deinit();
    const glow = try reg.register(.{ .name = "glow", .default = .{ .boolean = false } });
    const size = try reg.register(.{ .name = "size", .default = .{ .integer = 1 }, .max = 8 });
    // Chosen, though it is the default.
    try reg.setFromString("size", "1");

    try reg.setDefault("glow", "true");
    try reg.setDefault("size", "4");
    try std.testing.expectEqual(true, glow.value.boolean);
    try std.testing.expectEqual(1, size.value.integer);
    try std.testing.expectError(error.OutOfRange, reg.setDefault("size", "9"));

    try reg.set("glow", .{ .boolean = false });
    try reg.setDefault("glow", "true");
    try std.testing.expectEqual(false, glow.value.boolean);
    try reg.reset("glow");
    try reg.reset("size");
    try std.testing.expectEqual(true, glow.value.boolean);
    try std.testing.expectEqual(4, size.value.integer);
}
