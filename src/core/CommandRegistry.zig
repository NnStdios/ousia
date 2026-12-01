//! Console command registry: tokenizes a line, dispatches registered
//! commands, and treats `name value` as cvar get/set. Handlers write to a
//! caller-supplied writer, never stdout, so the console works headless
//! and in tests; `exec` reads files through an injected source (the
//! host routes it through the VFS), so core opens no files itself.

const std = @import("std");
const Cvar = @import("Cvar.zig");
const CvarRegistry = @import("CvarRegistry.zig");
const config_file = @import("config_file.zig");
const log = @import("log.zig");
const tokenizer = @import("tokenizer.zig");

/// Owns every registered command; names and descriptions live in an
/// internal arena freed by `deinit`. Reaches cvars through the linked
/// `CvarRegistry`; a command reaches its own state (e.g. keybinds)
/// through the context pointer it was registered with.
pub const CommandRegistry = @This();

pub const Error = error{
    DuplicateName,
    InvalidName,
    OutOfMemory,
};

/// Everything a dispatch can fail with; `execute` renders each as a
/// one-line message, `exec` additionally prefixes file and line.
pub const RunError = error{
    LineTooLong,
    TooManyArgs,
    UnterminatedQuote,
    TooDeep,
    Unknown,
    CvarUsage,
    ReadOnly,
    CheatsOff,
    OutOfRange,
    InvalidValue,
    InvalidName,
    DuplicateName,
    OutOfMemory,
} || std.Io.Writer.Error;

/// A console command handler: `ctx` is the `Spec.ctx` it was registered
/// with, `args` excludes the command name, `out` is where output belongs
/// (already line-buffered by the caller's flush).
pub const Handler = *const fn (self: *CommandRegistry, ctx: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) RunError!void;

/// Everything `register` needs.
pub const Spec = struct {
    name: []const u8,
    description: []const u8 = "",
    handler: Handler,
    /// Passed to every call of `handler`; must outlive the registration.
    ctx: ?*anyopaque = null,
};

/// Where `exec` reads files from; the host wires a source (the server
/// routes it through the VFS) and tests inject one.
pub const ExecSource = struct {
    ctx: *anyopaque,
    /// Reads `path` fully, allocated with `allocator`; null when the file
    /// cannot be read.
    read: *const fn (ctx: *anyopaque, path: []const u8, allocator: std.mem.Allocator) ?[]u8,
};

/// Deepest nesting of commands running commands (`exec` files, binds),
/// stopping runaway recursion such as a file execing itself.
pub const max_depth: u8 = 8;

allocator: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
commands: std.StringArrayHashMapUnmanaged(Command) = .empty,
cvars: *CvarRegistry,
exec_source: ?ExecSource = null,
depth: u8 = 0,

/// A registered console command.
pub const Command = struct {
    name: []const u8,
    description: []const u8,
    handler: Handler,
    ctx: ?*anyopaque,
};

/// Starts an empty registry over `cvars`.
pub fn init(allocator: std.mem.Allocator, cvars: *CvarRegistry) CommandRegistry {
    return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator), .cvars = cvars };
}

/// Frees the registry and every command in it.
pub fn deinit(self: *CommandRegistry) void {
    self.commands.deinit(self.allocator);
    self.arena.deinit();
}

/// Registers a command. Names are `[a-zA-Z0-9_+-]` (`+`/`-` for the
/// input impulses 2.2 adds) and lookup is case-sensitive like cvars. A
/// name already taken by a cvar is rejected too, so a command cannot
/// silently shadow it - register cvars first, since the cvar registry
/// cannot see commands. Registering during a dispatch is safe: dispatch
/// runs on a copy.
pub fn register(self: *CommandRegistry, spec: Spec) Error!void {
    if (spec.name.len == 0) return error.InvalidName;
    for (spec.name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '+' and c != '-') return error.InvalidName;
    }
    if (self.commands.contains(spec.name)) return error.DuplicateName;
    if (self.cvars.get(spec.name) != null) return error.DuplicateName;

    const a = self.arena.allocator();
    const name = try a.dupe(u8, spec.name);
    try self.commands.put(self.allocator, name, .{
        .name = name,
        .description = try a.dupe(u8, spec.description),
        .handler = spec.handler,
        .ctx = spec.ctx,
    });
}

/// Registers the built-ins: `help`, `cvar_list`, `echo`, `exec`.
pub fn registerBuiltins(self: *CommandRegistry) Error!void {
    try self.register(.{ .name = "help", .description = "list commands, or show one: help [name]", .handler = cmdHelp });
    try self.register(.{ .name = "cvar_list", .description = "list cvars in registration order, optionally by prefix", .handler = cmdCvarlist });
    try self.register(.{ .name = "echo", .description = "print the arguments", .handler = cmdEcho });
    try self.register(.{ .name = "exec", .description = "run every line of a file as console input", .handler = cmdExec });
}

/// Fails with `DuplicateName` (logging each name) when a command shares
/// its name with a cvar, which `register` cannot catch if the cvar came
/// later. Call once at bootstrap, after every command and cvar exists.
pub fn verifyNoShadows(self: *const CommandRegistry) error{DuplicateName}!void {
    var shadowed = false;
    for (self.commands.keys()) |name| {
        if (self.cvars.get(name) == null) continue;
        log.err(.core, "command {s} shadows the cvar of the same name", .{name});
        shadowed = true;
    }
    if (shadowed) return error.DuplicateName;
}

/// Sets where `exec` reads files from; call before the first `exec`.
pub fn setExecSource(self: *CommandRegistry, source: ?ExecSource) void {
    self.exec_source = source;
}

/// Runs one console line; errors become one-line messages on `out`.
/// Blank lines and comments are silently skipped. Safe to call from a
/// handler; nesting deeper than `max_depth` is refused with a message.
pub fn execute(self: *CommandRegistry, line: []const u8, out: *std.Io.Writer) void {
    self.executeLocated(line, null, out) catch {};
}

/// Where an error happened, for `exec`'s `file:line` prefixes.
const Location = struct {
    path: []const u8,
    line_no: usize,
};

/// Runs one line and reports failures on `out`, prefixed with `location`
/// when given; a writer failure propagates so a broken output pipe stops
/// an exec file instead of running it blind.
fn executeLocated(self: *CommandRegistry, line: []const u8, location: ?Location, out: *std.Io.Writer) std.Io.Writer.Error!void {
    if (self.depth >= max_depth) {
        try self.writeError(error.TooDeep, firstToken(line), location, out);
        return;
    }
    self.depth += 1;
    defer self.depth -= 1;

    var args_store: [tokenizer.max_args][]const u8 = undefined;
    var buf: [tokenizer.max_line_len]u8 = undefined;
    const args = tokenizer.tokenize(line, &args_store, &buf) catch |err| {
        try self.writeError(err, firstToken(line), location, out);
        return;
    };
    if (args.len == 0) return;
    self.dispatch(args, out) catch |err| {
        // The tokenized name, not the raw line: quoted names still resolve for cvar bounds.
        try self.writeError(err, args[0], location, out);
    };
}

fn dispatch(self: *CommandRegistry, args: []const []const u8, out: *std.Io.Writer) RunError!void {
    const name = args[0];
    if (self.commands.get(name)) |command| {
        const copy = command;
        return copy.handler(self, copy.ctx, args[1..], out);
    }
    try self.cvarLine(name, args[1..], out);
}

fn cvarLine(self: *CommandRegistry, name: []const u8, args: []const []const u8, out: *std.Io.Writer) RunError!void {
    const cvar = self.cvars.get(name) orelse return error.Unknown;
    if (args.len == 0) {
        try self.printCvar(cvar, out);
        return;
    }
    if (args.len != 1) return error.CvarUsage;
    self.cvars.setFromString(name, args[0]) catch |err| switch (err) {
        error.ReadOnly => return error.ReadOnly,
        error.CheatsOff => return error.CheatsOff,
        error.OutOfRange => return error.OutOfRange,
        error.InvalidValue => return error.InvalidValue,
        error.UnknownName => return error.Unknown,
        error.OutOfMemory => return error.OutOfMemory,
        // setFromString never yields these; the registry's shared error set carries them.
        error.InvalidName, error.DuplicateName => return error.Unknown,
    };
    try self.printCvar(cvar, out);
}

/// Prints one cvar as `name value # description (default d)`, with the
/// value in config format so the line re-parses as input.
fn printCvar(self: *CommandRegistry, cvar: *const Cvar, out: *std.Io.Writer) RunError!void {
    _ = self;
    try out.writeAll(cvar.name);
    try out.writeByte(' ');
    try config_file.writeValue(out, cvar.value);
    if (cvar.description.len > 0) try out.print(" # {s}", .{cvar.description});
    try out.writeAll(" (default ");
    try config_file.writeValue(out, cvar.default);
    try out.writeAll(")\n");
}

/// Renders `err` as one line on `out`, prefixed with `location`'s
/// `file:line` when present. A write failure propagates.
fn writeError(self: *CommandRegistry, err: RunError, name: []const u8, location: ?Location, out: *std.Io.Writer) std.Io.Writer.Error!void {
    if (location) |loc| try out.print("{s}:{d}: ", .{ loc.path, loc.line_no });
    switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.LineTooLong => try out.print("error: line longer than {d} bytes\n", .{tokenizer.max_line_len}),
        error.TooManyArgs => try out.print("error: more than {d} arguments\n", .{tokenizer.max_args}),
        error.UnterminatedQuote => try out.print("error: unterminated quote in {s}\n", .{name}),
        error.TooDeep => try out.print("error: {s}: commands nested deeper than {d}\n", .{ name, max_depth }),
        error.Unknown => try out.print("error: unknown command or cvar: {s}\n", .{name}),
        error.CvarUsage => try out.print("error: {s}: expected one value (quote values with spaces)\n", .{name}),
        error.ReadOnly => try out.print("error: {s} is readonly\n", .{name}),
        error.CheatsOff => try out.print("error: {s} is a cheat; set sv_cheats 1 first\n", .{name}),
        error.OutOfRange => {
            try out.print("error: {s} out of range [", .{name});
            if (self.cvars.get(name)) |cvar| {
                if (cvar.min) |m| try out.print("{d}", .{m}) else try out.writeAll("-inf");
                try out.writeAll(", ");
                if (cvar.max) |m| try out.print("{d}", .{m}) else try out.writeAll("inf");
            } else {
                try out.writeAll("?, ?");
            }
            try out.writeAll("]\n");
        },
        error.InvalidValue => try out.print("error: invalid value for {s}\n", .{name}),
        error.InvalidName => try out.print("error: invalid command name: {s}\n", .{name}),
        error.DuplicateName => try out.print("error: command already registered: {s}\n", .{name}),
        error.OutOfMemory => try out.writeAll("error: out of memory\n"),
    }
}

fn firstToken(line: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
    return trimmed[0..end];
}

fn cmdHelp(self: *CommandRegistry, _: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) RunError!void {
    if (args.len == 0) {
        var it = self.commands.iterator();
        while (it.next()) |entry| {
            try writeCommandLine(entry.key_ptr.*, entry.value_ptr.description, out);
        }
        return;
    }
    if (args.len > 1) {
        try out.writeAll("usage: help [name]\n");
        return;
    }
    const command = self.commands.get(args[0]) orelse {
        try out.print("no such command: {s}\n", .{args[0]});
        return;
    };
    try writeCommandLine(command.name, command.description, out);
}

fn writeCommandLine(name: []const u8, description: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    if (description.len == 0) {
        try out.print("{s}\n", .{name});
    } else {
        try out.print("{s} - {s}\n", .{ name, description });
    }
}

fn cmdCvarlist(self: *CommandRegistry, _: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) RunError!void {
    if (args.len > 1) {
        try out.writeAll("usage: cvar_list [prefix]\n");
        return;
    }
    var it = self.cvars.cvars.iterator();
    while (it.next()) |entry| {
        const cvar = entry.value_ptr.*;
        if (args.len == 1 and !std.mem.startsWith(u8, cvar.name, args[0])) continue;
        try out.writeAll(cvar.name);
        try out.writeByte(' ');
        try config_file.writeValue(out, cvar.value);
        if (cvar.description.len > 0) try out.print(" # {s}", .{cvar.description});
        try out.writeByte('\n');
    }
}

fn cmdEcho(self: *CommandRegistry, _: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) RunError!void {
    _ = self;
    for (args, 0..) |arg, i| {
        if (i > 0) try out.writeByte(' ');
        try out.writeAll(arg);
    }
    try out.writeByte('\n');
}

fn cmdExec(self: *CommandRegistry, _: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) RunError!void {
    if (args.len != 1) {
        try out.writeAll("usage: exec <file>\n");
        return;
    }
    const path = args[0];
    const source = self.exec_source orelse {
        try out.writeAll("exec: no file source configured\n");
        return;
    };
    const text = source.read(source.ctx, path, self.allocator) orelse {
        try out.print("exec: cannot read {s}\n", .{path});
        return;
    };
    defer self.allocator.free(text);

    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        line_no += 1;
        self.executeLocated(line, .{ .path = path, .line_no = line_no }, out) catch return error.WriteFailed;
    }
}

const Fixture = struct {
    var seen_arg_count: usize = 0;

    fn record(_: *CommandRegistry, _: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) RunError!void {
        seen_arg_count = args.len;
        try out.writeAll("recorded\n");
    }

    fn late(_: *CommandRegistry, _: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) RunError!void {
        _ = args;
        try out.writeAll("late!\n");
    }

    fn install(self: *CommandRegistry, _: ?*anyopaque, args: []const []const u8, out: *std.Io.Writer) RunError!void {
        _ = args;
        try self.register(.{ .name = "late", .description = "installed at dispatch time", .handler = late });
        try out.writeAll("installed\n");
    }
};

/// In-memory `ExecSource` for tests: `test.cfg` reads `content`, anything
/// else is missing.
const FakeFs = struct {
    content: []const u8 = "",
    reads: usize = 0,

    fn read(ctx: *anyopaque, path: []const u8, allocator: std.mem.Allocator) ?[]u8 {
        const fs: *FakeFs = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, path, "test.cfg")) return null;
        fs.reads += 1;
        return allocator.dupe(u8, fs.content) catch null;
    }
};

/// A sink that fails every drain, to exercise `WriteFailed` paths.
const FailingWriter = struct {
    writer: std.Io.Writer,

    fn init(buffer: []u8) FailingWriter {
        return .{ .writer = .{
            .vtable = &.{ .drain = drain, .sendFile = sendFile },
            .buffer = buffer,
        } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        _ = .{ w, data, splat };
        return error.WriteFailed;
    }

    fn sendFile(w: *std.Io.Writer, file_reader: *std.Io.File.Reader, limit: std.Io.Limit) std.Io.Writer.FileError!usize {
        _ = .{ w, file_reader, limit };
        return error.Unimplemented;
    }
};

/// Registers the shared cvar and command fixtures into caller-owned
/// registries (the command registry must point at the caller's cvar
/// registry, not a helper's).
fn setup(cvars: *CvarRegistry, commands: *CommandRegistry) !void {
    _ = try cvars.register(.{ .name = "sv_tick_rate", .description = "Simulation ticks per second", .default = .{ .integer = 128 }, .min = 1, .max = 1000 });
    _ = try cvars.register(.{ .name = "cl_fov", .default = .{ .floating = 90.0 } });
    _ = try cvars.register(.{ .name = "motd", .default = .{ .string = "" } });
    try commands.registerBuiltins();
    try commands.register(.{ .name = "record", .description = "records its args", .handler = Fixture.record });
}

fn outputOf(commands: *CommandRegistry, line: []const u8) ![]u8 {
    var allocating = std.Io.Writer.Allocating.init(std.testing.allocator);
    errdefer allocating.deinit();
    commands.execute(line, &allocating.writer);
    return allocating.toOwnedSlice();
}

test "CommandRegistry dispatches a command with its arguments" {
    Fixture.seen_arg_count = 0;
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);

    const got = try outputOf(&commands, "record  a \"b c\"");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("recorded\n", got);
    try std.testing.expectEqual(@as(usize, 2), Fixture.seen_arg_count);
}

test "CommandRegistry rejects duplicate and invalid names" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);

    try commands.register(.{ .name = "+attack", .handler = Fixture.record });
    try commands.register(.{ .name = "-move_back", .handler = Fixture.record });
    try std.testing.expectError(error.DuplicateName, commands.register(.{ .name = "echo", .handler = Fixture.record }));
    try std.testing.expectError(error.InvalidName, commands.register(.{ .name = "", .handler = Fixture.record }));
    try std.testing.expectError(error.InvalidName, commands.register(.{ .name = "has space", .handler = Fixture.record }));
    try std.testing.expectError(error.InvalidName, commands.register(.{ .name = "na\u{ef}ve", .handler = Fixture.record }));
}

test "CommandRegistry lookup is case-sensitive" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);

    const got = try outputOf(&commands, "HELP");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("error: unknown command or cvar: HELP\n", got);

    const got2 = try outputOf(&commands, "SV_TICK_RATE");
    defer std.testing.allocator.free(got2);
    try std.testing.expectEqualStrings("error: unknown command or cvar: SV_TICK_RATE\n", got2);
}

test "CommandRegistry rejects names shadowing a cvar" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);

    try std.testing.expectError(error.DuplicateName, commands.register(.{ .name = "motd", .handler = Fixture.record }));
    try std.testing.expectError(error.DuplicateName, commands.register(.{ .name = "sv_tick_rate", .handler = Fixture.record }));

    const got = try outputOf(&commands, "motd hello");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("motd \"hello\" (default \"\")\n", got);
}

test "CommandRegistry cvar get prints value, description, and default" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);

    const got = try outputOf(&commands, "sv_tick_rate");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("sv_tick_rate 128 # Simulation ticks per second (default 128)\n", got);

    const got2 = try outputOf(&commands, "cl_fov");
    defer std.testing.allocator.free(got2);
    try std.testing.expectEqualStrings("cl_fov 90 (default 90)\n", got2);

    const got3 = try outputOf(&commands, "motd");
    defer std.testing.allocator.free(got3);
    try std.testing.expectEqualStrings("motd \"\" (default \"\")\n", got3);
}

test "CommandRegistry cvar set applies and reports failures without changing the value" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);

    const got = try outputOf(&commands, "sv_tick_rate 64");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("sv_tick_rate 64 # Simulation ticks per second (default 128)\n", got);
    try std.testing.expectEqual(@as(i64, 64), cvars.get("sv_tick_rate").?.value.integer);

    const too_low = try outputOf(&commands, "sv_tick_rate 0");
    defer std.testing.allocator.free(too_low);
    try std.testing.expectEqualStrings("error: sv_tick_rate out of range [1, 1000]\n", too_low);

    const not_int = try outputOf(&commands, "sv_tick_rate abc");
    defer std.testing.allocator.free(not_int);
    try std.testing.expectEqualStrings("error: invalid value for sv_tick_rate\n", not_int);

    const extra = try outputOf(&commands, "sv_tick_rate 1 2");
    defer std.testing.allocator.free(extra);
    try std.testing.expectEqualStrings("error: sv_tick_rate: expected one value (quote values with spaces)\n", extra);

    const quoted = try outputOf(&commands, "\"sv_tick_rate\" 0");
    defer std.testing.allocator.free(quoted);
    try std.testing.expectEqualStrings("error: sv_tick_rate out of range [1, 1000]\n", quoted);

    _ = try cvars.register(.{ .name = "rate", .default = .{ .integer = 25000 }, .min = 1 });
    const min_only = try outputOf(&commands, "rate 0");
    defer std.testing.allocator.free(min_only);
    try std.testing.expectEqualStrings("error: rate out of range [1, inf]\n", min_only);

    _ = try cvars.register(.{ .name = "fov_max", .default = .{ .floating = 90.0 }, .max = 100.0 });
    const max_only = try outputOf(&commands, "fov_max 200");
    defer std.testing.allocator.free(max_only);
    try std.testing.expectEqualStrings("error: fov_max out of range [-inf, 100]\n", max_only);

    try std.testing.expectEqual(@as(i64, 64), cvars.get("sv_tick_rate").?.value.integer);
}

test "CommandRegistry readonly cvar reports readonly" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);
    _ = try cvars.register(.{
        .name = "version",
        .default = .{ .integer = 3 },
        .flags = Cvar.Flags.initMany(&.{.readonly}),
    });

    const got = try outputOf(&commands, "version 4");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("error: version is readonly\n", got);
    try std.testing.expectEqual(@as(i64, 3), cvars.get("version").?.value.integer);
}

test "CommandRegistry help lists and shows one command" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);

    const one = try outputOf(&commands, "help echo");
    defer std.testing.allocator.free(one);
    try std.testing.expectEqualStrings("echo - print the arguments\n", one);

    const none = try outputOf(&commands, "help nope");
    defer std.testing.allocator.free(none);
    try std.testing.expectEqualStrings("no such command: nope\n", none);

    const usage = try outputOf(&commands, "help a b");
    defer std.testing.allocator.free(usage);
    try std.testing.expectEqualStrings("usage: help [name]\n", usage);

    try commands.register(.{ .name = "nodesc", .handler = Fixture.record });
    const bare = try outputOf(&commands, "help nodesc");
    defer std.testing.allocator.free(bare);
    try std.testing.expectEqualStrings("nodesc\n", bare);

    const all = try outputOf(&commands, "help");
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.indexOf(u8, all, "echo - print the arguments\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "cvar_list - ") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "record - records its args\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\nnodesc\n") != null);
}

test "CommandRegistry cvar_list is registration-ordered with a prefix filter" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);
    _ = try cvars.register(.{ .name = "sv_lan", .default = .{ .boolean = false } });

    const filtered = try outputOf(&commands, "cvar_list sv_");
    defer std.testing.allocator.free(filtered);
    try std.testing.expectEqualStrings("sv_tick_rate 128 # Simulation ticks per second\nsv_lan false\n", filtered);

    const all = try outputOf(&commands, "cvar_list");
    defer std.testing.allocator.free(all);
    const tick = std.mem.indexOf(u8, all, "sv_tick_rate").?;
    const fov = std.mem.indexOf(u8, all, "cl_fov").?;
    const motd = std.mem.indexOf(u8, all, "motd").?;
    const lan = std.mem.indexOf(u8, all, "sv_lan").?;
    try std.testing.expect(tick < fov and fov < motd and motd < lan);
}

test "CommandRegistry echo joins arguments and prints empty lines" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);

    const joined = try outputOf(&commands, "echo a \"b c\"");
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("a b c\n", joined);

    const empty = try outputOf(&commands, "echo");
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqualStrings("\n", empty);
}

test "CommandRegistry exec runs file lines with per-line errors" {
    var fs = FakeFs{ .content = "sv_tick_rate 64\n\nnope 1\n" };
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);
    commands.setExecSource(.{ .ctx = &fs, .read = FakeFs.read });

    const got = try outputOf(&commands, "exec test.cfg");
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "sv_tick_rate 64 # Simulation ticks per second (default 128)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "test.cfg:3: error: unknown command or cvar: nope\n") != null);
    try std.testing.expectEqual(@as(i64, 64), cvars.get("sv_tick_rate").?.value.integer);
    try std.testing.expectEqual(@as(usize, 1), fs.reads);
}

test "CommandRegistry exec caps self-recursion" {
    var fs = FakeFs{ .content = "exec test.cfg\n" };
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);
    commands.setExecSource(.{ .ctx = &fs, .read = FakeFs.read });

    const got = try outputOf(&commands, "exec test.cfg");
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "error: exec: commands nested deeper than 8\n") != null);
    try std.testing.expectEqual(@as(usize, 8), fs.reads);
}

test "CommandRegistry exec reports missing files and no source" {
    var fs = FakeFs{};
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);

    const no_source = try outputOf(&commands, "exec test.cfg");
    defer std.testing.allocator.free(no_source);
    try std.testing.expectEqualStrings("exec: no file source configured\n", no_source);

    commands.setExecSource(.{ .ctx = &fs, .read = FakeFs.read });
    const missing = try outputOf(&commands, "exec other.cfg");
    defer std.testing.allocator.free(missing);
    try std.testing.expectEqualStrings("exec: cannot read other.cfg\n", missing);
}

test "CommandRegistry renders tokenizer failures as messages" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);

    const unterminated = try outputOf(&commands, "echo \"abc");
    defer std.testing.allocator.free(unterminated);
    try std.testing.expectEqualStrings("error: unterminated quote in echo\n", unterminated);

    const many = try std.testing.allocator.alloc(u8, 2 * (tokenizer.max_args + 1) - 1);
    defer std.testing.allocator.free(many);
    for (many, 0..) |*b, i| b.* = if (i % 2 == 0) 'a' else ' ';
    const too_many_args = try outputOf(&commands, many);
    defer std.testing.allocator.free(too_many_args);
    try std.testing.expectEqualStrings("error: more than 64 arguments\n", too_many_args);

    const long = try std.testing.allocator.alloc(u8, tokenizer.max_line_len + 1);
    defer std.testing.allocator.free(long);
    @memset(long, 'a');
    const too_long = try outputOf(&commands, long);
    defer std.testing.allocator.free(too_long);
    try std.testing.expectEqualStrings("error: line longer than 1024 bytes\n", too_long);
}

test "CommandRegistry exec prefixes tokenizer failures with file and line" {
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    try content.appendSlice(std.testing.allocator, "echo \"unterminated\n");
    for (0..tokenizer.max_args + 1) |_| try content.appendSlice(std.testing.allocator, "a ");
    try content.append(std.testing.allocator, '\n');
    for (0..tokenizer.max_line_len + 1) |_| try content.append(std.testing.allocator, 'a');

    var fs = FakeFs{ .content = content.items };
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);
    commands.setExecSource(.{ .ctx = &fs, .read = FakeFs.read });

    const got = try outputOf(&commands, "exec test.cfg");
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "test.cfg:1: error: unterminated quote in echo\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "test.cfg:2: error: more than 64 arguments\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "test.cfg:3: error: line longer than 1024 bytes\n") != null);
}

test "CommandRegistry exec stops the file when the writer fails" {
    var fs = FakeFs{ .content = "echo aaaaaaaaaaaaaaaa\nsv_tick_rate 64\n" };
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);
    commands.setExecSource(.{ .ctx = &fs, .read = FakeFs.read });

    var buf: [8]u8 = undefined;
    var failing = FailingWriter.init(&buf);
    commands.execute("exec test.cfg", &failing.writer);
    try std.testing.expectEqual(@as(i64, 128), cvars.get("sv_tick_rate").?.value.integer);
}

test "CommandRegistry registering during dispatch is safe" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try setup(&cvars, &commands);
    try commands.register(.{ .name = "install", .handler = Fixture.install });

    const installed = try outputOf(&commands, "install");
    defer std.testing.allocator.free(installed);
    try std.testing.expectEqualStrings("installed\n", installed);

    const late = try outputOf(&commands, "late");
    defer std.testing.allocator.free(late);
    try std.testing.expectEqualStrings("late!\n", late);
}

test "CommandRegistry passes the registered context to the handler" {
    const Counter = struct {
        calls: usize = 0,

        fn bump(_: *CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) RunError!void {
            const counter: *@This() = @ptrCast(@alignCast(ctx.?));
            counter.calls += 1;
        }
    };
    var counter = Counter{};
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try commands.register(.{ .name = "bump", .handler = Counter.bump, .ctx = &counter });

    const got = try outputOf(&commands, "bump");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
}

test "CommandRegistry caps any command that runs itself" {
    const Loop = struct {
        var runs: usize = 0;

        fn again(self: *CommandRegistry, _: ?*anyopaque, _: []const []const u8, out: *std.Io.Writer) RunError!void {
            runs += 1;
            self.execute("again", out);
        }
    };
    Loop.runs = 0;
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try commands.register(.{ .name = "again", .handler = Loop.again });

    const got = try outputOf(&commands, "again");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("error: again: commands nested deeper than 8\n", got);
    try std.testing.expectEqual(@as(usize, max_depth), Loop.runs);
    try std.testing.expectEqual(@as(u8, 0), commands.depth);
}

test "CommandRegistry verifyNoShadows catches a cvar registered after a command" {
    var cvars = CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try commands.registerBuiltins();
    try commands.verifyNoShadows();

    _ = try cvars.register(.{ .name = "echo", .default = .{ .integer = 0 } });
    try std.testing.expectError(error.DuplicateName, commands.verifyNoShadows());
}
