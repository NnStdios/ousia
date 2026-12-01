//! The drop-down developer console: a scrollback of log entries and
//! command output, and an input line with history and tab completion that
//! runs commands through `CommandRegistry`.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const zclay = @import("zclay");
const Completion = @import("Completion.zig");
const ConsoleHistory = @import("ConsoleHistory.zig");
const FontSet = @import("font/FontSet.zig");
const LineEdit = @import("LineEdit.zig");
const LogQueue = @import("LogQueue.zig");
const Scrollback = @import("Scrollback.zig");
const SmoothScroll = @import("SmoothScroll.zig");
const Ui = @import("Ui.zig");

const log = core.log;
const Color = renderer.DrawList.Color;

/// Owns its scrollback, history, and log queue; free with `deinit`. While
/// alive it is the logger's sink, so it must not move after `init`. Main
/// thread only.
pub const Console = @This();

/// What a key press asks of the console; the client maps its keys to these.
pub const Key = enum {
    toggle,
    close,
    enter,
    backspace,
    delete,
    left,
    right,
    home,
    end,
    history_older,
    history_newer,
    complete,
    page_up,
    page_down,
};

const scrollback_lines = 512;
const log_queue_bytes = 64 * 1024;
const font_size = 16;
const wheel_lines = 3;
/// Most completion matches listed at once.
const max_listed_matches = 32;
const prompt = "] ";
const caret_width = 2;
/// How much of the screen's height the open console covers.
const screen_fraction = 0.5;

const background_color: Color = .{ 0.015, 0.018, 0.025, 0.93 };
const separator_color: Color = .{ 0.25, 0.3, 0.4, 1 };
const caret_color: Color = .{ 1.0, 0.6, 0.1, 1 };

const lines_id = "console_lines";

/// The `console_log_level` default: info, so debug noise stays out unless asked for.
const default_log_level: log.Level = .info;

gpa: std.mem.Allocator,
queue: LogQueue,
scrollback: Scrollback,
history: ConsoleHistory,
completion: Completion,
edit: LineEdit = .{},
/// Pixels scrolled up from the newest line.
scroll: SmoothScroll = .{},
output: std.Io.Writer.Allocating,
/// Also receives command output when set (e.g. stdout), so it shows in a terminal too.
mirror: ?*std.Io.Writer = null,
is_open: bool = false,
/// From the last layout: the content's height, and how far it can scroll.
content_height: f32 = 0,
view_height: f32 = 0,
line_height: f32 = font_size,
message_buffer: [LogQueue.max_message_len]u8 = undefined,
line_buffer: [LogQueue.max_message_len + 32]u8 = undefined,
prompt_buffer: [prompt.len + LineEdit.max_len]u8 = undefined,

/// A closed console. Installs itself as the logger's sink, so call it
/// early to keep startup entries.
pub fn init(console: *Console, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
    console.* = .{
        .gpa = gpa,
        .queue = undefined,
        .scrollback = try .init(gpa, scrollback_lines),
        .history = .init(gpa),
        .completion = .init(gpa),
        .output = .init(gpa),
    };
    errdefer console.scrollback.deinit();
    try console.queue.init(gpa, log_queue_bytes);
    log.setSinkLevel(default_log_level);
    console.queue.install();
}

/// Stops being the logger's sink and frees everything.
pub fn deinit(console: *Console) void {
    console.queue.uninstall();
    console.queue.deinit(console.gpa);
    console.scrollback.deinit();
    console.history.deinit();
    console.completion.deinit();
    console.output.deinit();
}

/// Registers `console_log_level`, which sets the lowest level the console shows.
pub fn registerCvars(cvars: *core.CvarRegistry) core.CvarRegistry.Error!void {
    _ = try cvars.register(.{
        .name = "console_log_level",
        .description = "Lowest log level the console shows: 0 debug, 1 info, 2 warn, 3 err",
        .flags = .initOne(.client),
        .default = .{ .integer = @backingInt(default_log_level) },
        .min = 0,
        .max = @backingInt(log.Level.err),
        .choices = &.{ "debug", "info", "warn", "err" },
    });
    try cvars.addCallback("console_log_level", .{ .function = applyLogLevel });
}

fn applyLogLevel(_: ?*anyopaque, cvar: *const core.Cvar, _: core.Cvar.Value) void {
    log.setSinkLevel(@fromBackingInt(@intCast(cvar.value.integer))); // range-checked by the cvar
}

/// Registers `clear`; `console` must outlive `commands`.
pub fn registerCommands(console: *Console, commands: *core.CommandRegistry) core.CommandRegistry.Error!void {
    try commands.register(.{ .name = "clear", .description = "empty the console's scrollback", .handler = cmdClear, .ctx = console });
}

fn cmdClear(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
    const console: *Console = @ptrCast(@alignCast(ctx.?));
    // Output from earlier commands on the same line still reaches the mirror.
    try console.flushOutput();
    console.scrollback.clear();
    console.scroll.target = 0;
    console.scroll.position = 0;
}

/// Where command output belongs; it reaches the scrollback on `update`.
pub fn writer(console: *Console) *std.Io.Writer {
    return &console.output.writer;
}

/// Acts on a key press, repeats included; entered lines run through `commands`.
pub fn handleKey(console: *Console, key: Key, commands: *core.CommandRegistry) std.mem.Allocator.Error!void {
    switch (key) {
        .toggle => console.is_open = !console.is_open,
        .close => console.is_open = false,
        .enter => try console.submit(commands),
        .backspace => console.edit.backspace(),
        .delete => console.edit.delete(),
        .left => console.edit.left(),
        .right => console.edit.right(),
        .home => console.edit.home(),
        .end => console.edit.end(),
        .history_older => if (console.history.older(console.edit.text())) |line| console.edit.set(line),
        .history_newer => if (console.history.newer()) |line| console.edit.set(line),
        .complete => try console.complete(commands),
        .page_up => console.scrollBy(console.view_height / 2),
        .page_down => console.scrollBy(-console.view_height / 2),
    }
}

/// Types `utf8` at the caret.
pub fn handleText(console: *Console, utf8: []const u8) void {
    console.edit.insert(utf8);
}

/// Scrolls by wheel notches; positive is up, towards older lines.
pub fn handleWheel(console: *Console, notches: f32) void {
    console.scrollBy(notches * wheel_lines * console.line_height);
}

fn scrollBy(console: *Console, pixels: f32) void {
    console.scroll.scrollBy(pixels, console.content_height - console.view_height);
}

fn submit(console: *Console, commands: *core.CommandRegistry) std.mem.Allocator.Error!void {
    const line = console.edit.text();
    try console.addOutput(.input, console.format(prompt ++ "{s}\n", .{line}));
    try console.history.add(line);
    commands.execute(line, console.writer());
    try console.flushOutput();
    console.edit.clear();
    console.scroll.target = 0;
}

/// Completes the command or cvar name being typed: fully when one name
/// matches, else to what the matches share, listing them.
fn complete(console: *Console, commands: *const core.CommandRegistry) std.mem.Allocator.Error!void {
    const typed = console.edit.text();
    if (std.mem.indexOfAny(u8, typed, " \t") != null) return;
    try console.completion.gather(typed, commands);
    const matches = console.completion.matches.items;
    switch (matches.len) {
        0 => return,
        1 => {
            console.edit.set(matches[0]);
            console.edit.insert(" ");
            return;
        },
        else => {},
    }
    try console.addOutput(.input, console.format(prompt ++ "{s}", .{typed}));
    for (matches[0..@min(matches.len, max_listed_matches)]) |name| try console.addOutput(.output, name);
    if (matches.len > max_listed_matches) {
        try console.addOutput(.output, console.format("... and {d} more", .{matches.len - max_listed_matches}));
    }
    console.edit.set(console.completion.commonPrefix());
}

/// Moves new log entries and command output into the scrollback and
/// advances scrolling by `dt` seconds. Call once per frame, before `declare`.
pub fn update(console: *Console, dt: f32) std.mem.Allocator.Error!void {
    const dropped = console.queue.takeDropped();
    if (dropped > 0) {
        try console.addOutput(.warn, console.format("{d} log lines dropped", .{dropped}));
    }
    while (console.queue.pop(&console.message_buffer)) |entry| {
        const text = console.format("[{t}] {s}", .{ entry.scope, entry.message });
        try console.addOutput(kindOf(entry.level), text);
    }
    try console.flushOutput();
    console.scroll.update(dt);
}

fn format(console: *Console, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(&console.line_buffer, fmt, args) catch unreachable; // sized for the longest message or input line plus a short prefix
}

fn kindOf(level: log.Level) Scrollback.Kind {
    return switch (level) {
        .debug => .debug,
        .info => .info,
        .warn => .warn,
        .err => .err,
    };
}

fn flushOutput(console: *Console) std.mem.Allocator.Error!void {
    const bytes = console.output.written();
    if (console.mirror) |mirror| {
        // Best effort, like the logger's stderr: a terminal going away must not break the console.
        mirror.writeAll(bytes) catch {};
        mirror.flush() catch {};
    }
    try console.addOutput(.output, bytes);
    console.output.clearRetainingCapacity();
}

/// Adds `text` line by line, without the empty piece after a final newline.
fn addOutput(console: *Console, kind: Scrollback.Kind, text: []const u8) std.mem.Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    if (text.len == 0) return;
    while (lines.next()) |line| try console.scrollback.append(kind, line);
}

/// Declares the console's elements, in `face`, when it is open; call
/// between `ui.begin` and `ui.end`, after the screen it covers.
pub fn declare(console: *Console, ui: *const Ui, face: FontSet.FaceId) void {
    if (!console.is_open) return;
    console.followContent();
    console.line_height = ui.measure.measure(face, font_size, prompt).height;
    const font = Ui.fontId(face);
    zclay.UI()(.{
        .id = .ID("console"),
        .floating = .{ .attach_to = .to_root, .z_index = 100 },
        .layout = .{
            .direction = .top_to_bottom,
            // Clay sizes floating elements by grow, fit, or fixed only, never percent.
            .sizing = .{ .w = .grow, .h = .fixed(@as(f32, @floatFromInt(ui.size.height)) * screen_fraction) },
            .padding = .all(8),
            .child_gap = 6,
        },
        .background_color = background_color,
    })({
        console.declareLines(font);
        zclay.UI()(.{ .layout = .{ .sizing = .{ .w = .grow, .h = .fixed(1) } }, .background_color = separator_color })({});
        console.declareInput(ui, face);
    });
}

/// Keeps the shown lines in place when lines arrive while scrolled up,
/// using the previous layout's sizes.
fn followContent(console: *Console) void {
    const data = zclay.getScrollContainerData(.ID(lines_id));
    if (!data.found) return;
    const height = data.content_dimensions.h;
    if (console.scroll.target > 0) console.scroll.shift(height - console.content_height);
    console.content_height = height;
    console.view_height = data.scroll_container_dimensions.h;
    console.scroll.clamp(console.content_height - console.view_height);
}

fn declareLines(console: *const Console, font: u16) void {
    // Pinned to the newest line, bottom alignment shows new lines in the
    // frame they arrive; scrolled up, the view is anchored to the top
    // instead, so arriving lines do not move it.
    const pinned = console.scroll.position == 0;
    const limit = console.content_height - console.view_height;
    zclay.UI()(.{
        .id = .ID(lines_id),
        .layout = .{
            .direction = .top_to_bottom,
            .sizing = .grow,
            .child_alignment = .{ .y = if (pinned) .bottom else .top },
        },
        .clip = .{
            .horizontal = true,
            .vertical = true,
            // Whole pixels, so the lines do not shimmer as they ease.
            .child_offset = .{ .x = 0, .y = if (pinned) 0 else @round(console.scroll.position - limit) },
        },
    })({
        for (0..console.scrollback.count) |i| {
            const line = console.scrollback.get(i);
            zclay.text(line.text, .{ .font_id = font, .font_size = font_size, .color = colorOf(line.kind) });
        }
    });
}

fn declareInput(console: *Console, ui: *const Ui, face: FontSet.FaceId) void {
    const font = Ui.fontId(face);
    @memcpy(console.prompt_buffer[0..prompt.len], prompt);
    const typed = console.edit.text();
    @memcpy(console.prompt_buffer[prompt.len..][0..typed.len], typed);
    const shown = console.prompt_buffer[0 .. prompt.len + typed.len];
    const caret_x = ui.measure.measure(face, font_size, shown[0 .. prompt.len + console.edit.caret]).width;
    zclay.UI()(.{ .layout = .{ .sizing = .{ .w = .grow, .h = .fit } } })({
        zclay.text(shown, .{ .font_id = font, .font_size = font_size, .color = colorOf(.input), .wrap_mode = .none });
        zclay.UI()(.{
            .floating = .{ .attach_to = .to_parent, .offset = .{ .x = caret_x, .y = 0 }, .z_index = 101 },
            .layout = .{ .sizing = .{ .w = .fixed(caret_width), .h = .fixed(console.line_height) } },
            .background_color = caret_color,
        })({});
    });
}

fn colorOf(kind: Scrollback.Kind) Color {
    return switch (kind) {
        .input => .{ 0.95, 0.85, 0.6, 1 },
        .output => .{ 0.85, 0.87, 0.9, 1 },
        .debug => .{ 0.45, 0.5, 0.55, 1 },
        .info => .{ 0.65, 0.7, 0.78, 1 },
        .warn => .{ 1.0, 0.8, 0.3, 1 },
        .err => .{ 1.0, 0.4, 0.35, 1 },
    };
}

test "clear empties the scrollback, its own input line included" {
    var console: Console = undefined;
    try console.init(std.testing.allocator);
    defer console.deinit();
    var cvars = core.CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    var commands = core.CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try commands.registerBuiltins();
    try console.registerCommands(&commands);

    for ([_][]const u8{ "echo before", "clear" }) |line| {
        console.handleText(line);
        try console.handleKey(.enter, &commands);
    }
    try std.testing.expectEqual(0, console.scrollback.count);
}
