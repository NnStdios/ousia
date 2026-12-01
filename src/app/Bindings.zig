//! The key binding table: which console line each key runs. Provides the
//! `bind` and `unbind` console commands and runs bound lines on input.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");

const CommandRegistry = core.CommandRegistry;
const InputEvent = platform.InputEvent;
const Key = InputEvent.Key;

/// Owns a copy of every bound line; free with `deinit`. Main thread only.
pub const Bindings = @This();

/// Errors from changing a binding.
pub const Error = error{ LineTooLong, OutOfMemory };

gpa: std.mem.Allocator,
lines: std.EnumArray(Key, ?[]u8) = .initFill(null),
/// The table `markDefaults` saw, which `save` writes only the changes from.
defaults: std.EnumArray(Key, ?[]u8) = .initFill(null),

/// Starts with every key unbound.
pub fn init(gpa: std.mem.Allocator) Bindings {
    return .{ .gpa = gpa };
}

/// Frees every bound line.
pub fn deinit(self: *Bindings) void {
    for (&self.lines.values) |line| if (line) |owned| self.gpa.free(owned);
    for (&self.defaults.values) |line| if (line) |owned| self.gpa.free(owned);
}

/// Takes the table as it is now as the defaults, once they have run and
/// before the player's own binds do.
pub fn markDefaults(self: *Bindings) std.mem.Allocator.Error!void {
    for (std.enums.values(Key)) |key| {
        if (self.defaults.get(key)) |owned| self.gpa.free(owned);
        self.defaults.set(key, null);
        const line = self.get(key) orelse continue;
        self.defaults.set(key, try self.gpa.dupe(u8, line));
    }
}

/// Binds `key` to a console line, replacing any earlier binding.
pub fn set(self: *Bindings, key: Key, line: []const u8) Error!void {
    if (line.len > core.tokenizer.max_line_len) return error.LineTooLong;
    const copy = try self.gpa.dupe(u8, line);
    self.clear(key);
    self.lines.set(key, copy);
}

/// Unbinds `key`; a no-op when it is not bound.
pub fn clear(self: *Bindings, key: Key) void {
    if (self.lines.get(key)) |owned| self.gpa.free(owned);
    self.lines.set(key, null);
}

/// Unbinds every key bound to exactly `line`.
pub fn clearLine(self: *Bindings, line: []const u8) void {
    for (std.enums.values(Key)) |key| {
        const bound = self.get(key) orelse continue;
        if (std.mem.eql(u8, bound, line)) self.clear(key);
    }
}

/// Unbinds every key.
pub fn clearAll(self: *Bindings) void {
    for (std.enums.values(Key)) |key| self.clear(key);
}

/// The line bound to `key`, valid until it is rebound or cleared.
pub fn get(self: *const Bindings, key: Key) ?[]const u8 {
    return self.lines.get(key);
}

/// Registers `bind`, `unbind`, and `unbind_all`; `self` must outlive `commands`.
pub fn registerCommands(self: *Bindings, commands: *CommandRegistry) CommandRegistry.Error!void {
    try commands.register(.{ .name = "bind", .description = "bind a key to a command, or show it: bind <key> [command]", .handler = cmdBind, .ctx = self });
    try commands.register(.{ .name = "unbind", .description = "remove a key's binding: unbind <key>", .handler = cmdUnbind, .ctx = self });
    try commands.register(.{ .name = "unbind_all", .description = "remove every key's binding", .handler = cmdUnbindAll, .ctx = self });
}

/// Writes console lines that rebuild this table when run after the defaults:
/// only the keys that differ, so a bind added to the defaults later still
/// reaches players.
pub fn save(self: *const Bindings, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (std.enums.values(Key)) |key| {
        const default = self.defaults.get(key);
        const line = self.get(key) orelse {
            if (default != null) try w.print("unbind {t}\n", .{key});
            continue;
        };
        if (default) |same| if (std.mem.eql(u8, same, line)) continue;
        try w.print("bind {t} ", .{key});
        try core.config_file.writeValue(w, .{ .string = line });
        try w.writeByte('\n');
    }
}

/// Runs the lines bound to the keys in `event`. A key going down runs its
/// line; going up runs the `-` form of a `+` line (Source-style impulses).
/// Repeats are ignored; each wheel notch is a press and release.
pub fn handle(self: *const Bindings, event: InputEvent, commands: *CommandRegistry, out: *std.Io.Writer) void {
    switch (event.kind) {
        .key => |change| {
            if (change.repeat) return;
            if (change.down) self.press(change.key, commands, out) else self.release(change.key, commands, out);
        },
        .wheel => |wheel| {
            const key: Key = if (wheel.y > 0) .mwheelup else .mwheeldown;
            for (0..@abs(wheel.y)) |_| {
                self.press(key, commands, out);
                self.release(key, commands, out);
            }
        },
        .mouse_motion, .text => {},
    }
}

fn press(self: *const Bindings, key: Key, commands: *CommandRegistry, out: *std.Io.Writer) void {
    const line = self.get(key) orelse return;
    commands.execute(line, out);
}

fn release(self: *const Bindings, key: Key, commands: *CommandRegistry, out: *std.Io.Writer) void {
    const line = self.get(key) orelse return;
    if (line.len == 0 or line[0] != '+') return;
    var buf: [core.tokenizer.max_line_len]u8 = undefined;
    @memcpy(buf[0..line.len], line);
    buf[0] = '-';
    commands.execute(buf[0..line.len], out);
}

fn cmdBind(_: *CommandRegistry, ctx: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) CommandRegistry.RunError!void {
    const self: *Bindings = @ptrCast(@alignCast(ctx.?));
    if (args.len == 0) return out.writeAll("usage: bind <key> [command]\n");
    const key = Key.parse(args[0]) orelse return out.print("bind: unknown key {s}\n", .{args[0]});
    if (args.len == 1) {
        const line = self.get(key) orelse return out.print("{s} is not bound\n", .{@tagName(key)});
        return out.print("{s} = \"{s}\"\n", .{ @tagName(key), line });
    }
    var buf: [core.tokenizer.max_line_len]u8 = undefined;
    var joined: std.Io.Writer = .fixed(&buf);
    for (args[1..], 0..) |arg, i| {
        if (i > 0) joined.writeByte(' ') catch return error.LineTooLong;
        joined.writeAll(arg) catch return error.LineTooLong;
    }
    self.set(key, joined.buffered()) catch |err| switch (err) {
        error.LineTooLong => return error.LineTooLong,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn cmdUnbind(_: *CommandRegistry, ctx: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) CommandRegistry.RunError!void {
    const self: *Bindings = @ptrCast(@alignCast(ctx.?));
    if (args.len != 1) return out.writeAll("usage: unbind <key>\n");
    const key = Key.parse(args[0]) orelse return out.print("unbind: unknown key {s}\n", .{args[0]});
    self.clear(key);
}

fn cmdUnbindAll(_: *CommandRegistry, ctx: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) CommandRegistry.RunError!void {
    const self: *Bindings = @ptrCast(@alignCast(ctx.?));
    if (args.len != 0) return out.writeAll("usage: unbind_all\n");
    self.clearAll();
}

/// Counts runs of `+go`, `-go`, and `fire` for the tests below.
const Probe = struct {
    pressed: usize = 0,
    released: usize = 0,
    fired: usize = 0,

    fn register(probe: *Probe, commands: *CommandRegistry) !void {
        try commands.register(.{ .name = "+go", .handler = plusGo, .ctx = probe });
        try commands.register(.{ .name = "-go", .handler = minusGo, .ctx = probe });
        try commands.register(.{ .name = "fire", .handler = fire, .ctx = probe });
    }

    fn of(ctx: ?*anyopaque) *Probe {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn plusGo(_: *CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) CommandRegistry.RunError!void {
        of(ctx).pressed += 1;
    }

    fn minusGo(_: *CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) CommandRegistry.RunError!void {
        of(ctx).released += 1;
    }

    fn fire(_: *CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) CommandRegistry.RunError!void {
        of(ctx).fired += 1;
    }
};

fn keyEvent(key: Key, down: bool, repeat: bool) InputEvent {
    return .{ .time_ns = 0, .kind = .{ .key = .{ .key = key, .down = down, .repeat = repeat } } };
}

test "Bindings set replaces and clear frees" {
    var bindings = Bindings.init(std.testing.allocator);
    defer bindings.deinit();
    try bindings.set(.w, "+move_forward");
    try bindings.set(.w, "+move_back");
    try std.testing.expectEqualStrings("+move_back", bindings.get(.w).?);
    bindings.clear(.w);
    bindings.clear(.w);
    try std.testing.expectEqual(@as(?[]const u8, null), bindings.get(.w));
    const too_long: [core.tokenizer.max_line_len + 1]u8 = @splat('x');
    try std.testing.expectError(error.LineTooLong, bindings.set(.a, &too_long));
}

test "clearLine unbinds only the keys bound to exactly that line" {
    var bindings = Bindings.init(std.testing.allocator);
    defer bindings.deinit();
    try bindings.set(.space, "+jump");
    try bindings.set(.mwheelup, "+jump");
    try bindings.set(.j, "+jump; say hi");
    try bindings.set(.w, "+move_forward");
    bindings.clearLine("+jump");
    try std.testing.expectEqual(@as(?[]const u8, null), bindings.get(.space));
    try std.testing.expectEqual(@as(?[]const u8, null), bindings.get(.mwheelup));
    try std.testing.expectEqualStrings("+jump; say hi", bindings.get(.j).?);
    try std.testing.expectEqualStrings("+move_forward", bindings.get(.w).?);
    bindings.clearAll();
    try std.testing.expectEqual(@as(?[]const u8, null), bindings.get(.w));
}

test "bind and unbind console commands edit the table" {
    const gpa = std.testing.allocator;
    var cvars = core.CvarRegistry.init(gpa);
    defer cvars.deinit();
    var commands = CommandRegistry.init(gpa, &cvars);
    defer commands.deinit();
    var bindings = Bindings.init(gpa);
    defer bindings.deinit();
    try bindings.registerCommands(&commands);

    var output = std.Io.Writer.Allocating.init(gpa);
    defer output.deinit();
    commands.execute("bind MOUSE1 say \"hello there\"", &output.writer);
    try std.testing.expectEqualStrings("say hello there", bindings.get(.mouse1).?);
    commands.execute("bind mouse1", &output.writer);
    commands.execute("bind nokey +go", &output.writer);
    commands.execute("unbind mouse1", &output.writer);
    commands.execute("bind mouse1", &output.writer);
    try std.testing.expectEqualStrings(
        "mouse1 = \"say hello there\"\nbind: unknown key nokey\nmouse1 is not bound\n",
        output.written(),
    );
}

test "Bindings run + lines on press and their - form on release" {
    const gpa = std.testing.allocator;
    var cvars = core.CvarRegistry.init(gpa);
    defer cvars.deinit();
    var commands = CommandRegistry.init(gpa, &cvars);
    defer commands.deinit();
    var probe = Probe{};
    try probe.register(&commands);
    var bindings = Bindings.init(gpa);
    defer bindings.deinit();
    try bindings.set(.w, "+go");
    try bindings.set(.mouse1, "fire");

    var discard: std.Io.Writer.Discarding = .init(&.{});
    const out = &discard.writer;
    bindings.handle(keyEvent(.w, true, false), &commands, out);
    bindings.handle(keyEvent(.w, true, true), &commands, out);
    bindings.handle(keyEvent(.w, false, false), &commands, out);
    bindings.handle(keyEvent(.mouse1, true, false), &commands, out);
    bindings.handle(keyEvent(.mouse1, false, false), &commands, out);
    bindings.handle(keyEvent(.a, true, false), &commands, out);
    try std.testing.expectEqual(Probe{ .pressed = 1, .released = 1, .fired = 1 }, probe);
}

test "Bindings fire once per wheel notch" {
    const gpa = std.testing.allocator;
    var cvars = core.CvarRegistry.init(gpa);
    defer cvars.deinit();
    var commands = CommandRegistry.init(gpa, &cvars);
    defer commands.deinit();
    var probe = Probe{};
    try probe.register(&commands);
    var bindings = Bindings.init(gpa);
    defer bindings.deinit();
    try bindings.set(.mwheelup, "fire");
    try bindings.set(.mwheeldown, "+go");

    var discard: std.Io.Writer.Discarding = .init(&.{});
    bindings.handle(.{ .time_ns = 0, .kind = .{ .wheel = .{ .x = 0, .y = 3 } } }, &commands, &discard.writer);
    bindings.handle(.{ .time_ns = 0, .kind = .{ .wheel = .{ .x = 0, .y = -2 } } }, &commands, &discard.writer);
    bindings.handle(.{ .time_ns = 0, .kind = .{ .wheel = .{ .x = 4, .y = 0 } } }, &commands, &discard.writer);
    try std.testing.expectEqual(Probe{ .pressed = 2, .released = 2, .fired = 3 }, probe);
}

test "saved binds rebuild the same table over the defaults, quotes and all" {
    const gpa = std.testing.allocator;
    var cvars = core.CvarRegistry.init(gpa);
    defer cvars.deinit();
    var commands = CommandRegistry.init(gpa, &cvars);
    defer commands.deinit();
    var saved = Bindings.init(gpa);
    defer saved.deinit();
    try saved.set(.w, "+move_forward");
    try saved.set(.s, "+move_back");
    try saved.set(.a, "+move_left");
    try saved.markDefaults();
    saved.clear(.s);
    try saved.set(.a, "+move_right");
    try saved.set(.mouse1, "say \"hi\\ there\"  # not a comment");
    var text = std.Io.Writer.Allocating.init(gpa);
    defer text.deinit();
    try saved.save(&text.writer);

    var loaded = Bindings.init(gpa);
    defer loaded.deinit();
    try loaded.registerCommands(&commands);
    try loaded.set(.w, "+move_forward");
    try loaded.set(.s, "+move_back");
    try loaded.set(.a, "+move_left");
    var output = std.Io.Writer.Allocating.init(gpa);
    defer output.deinit();
    var lines = std.mem.splitScalar(u8, text.written(), '\n');
    while (lines.next()) |line| commands.execute(line, &output.writer);

    try std.testing.expectEqualStrings("", output.written());
    for (std.enums.values(Key)) |key| {
        const want = saved.get(key) orelse {
            try std.testing.expectEqual(@as(?[]const u8, null), loaded.get(key));
            continue;
        };
        try std.testing.expectEqualStrings(want, loaded.get(key).?);
    }
}

test "a bind added to the defaults reaches a table saved before it existed" {
    const gpa = std.testing.allocator;
    var cvars = core.CvarRegistry.init(gpa);
    defer cvars.deinit();
    var commands = CommandRegistry.init(gpa, &cvars);
    defer commands.deinit();
    var saved = Bindings.init(gpa);
    defer saved.deinit();
    try saved.set(.w, "+move_forward");
    try saved.markDefaults();
    try saved.set(.q, "+move_back");
    var text = std.Io.Writer.Allocating.init(gpa);
    defer text.deinit();
    try saved.save(&text.writer);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "bind w") == null);

    var loaded = Bindings.init(gpa);
    defer loaded.deinit();
    try loaded.registerCommands(&commands);
    try loaded.set(.w, "+move_forward");
    try loaded.set(.mouse1, "+attack");
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var lines = std.mem.splitScalar(u8, text.written(), '\n');
    while (lines.next()) |line| commands.execute(line, &discard.writer);

    try std.testing.expectEqualStrings("+attack", loaded.get(.mouse1).?);
    try std.testing.expectEqualStrings("+move_back", loaded.get(.q).?);
}
