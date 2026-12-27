//! The drop-down developer console: a scrollback of log entries and
//! command output, and an input line with history and tab completion that
//! runs commands through `CommandRegistry`. Text in both can be selected
//! and copied.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const zclay = @import("zclay");
const Clipboard = @import("Clipboard.zig");
const Completion = @import("Completion.zig");
const ConsoleHistory = @import("ConsoleHistory.zig");
const FontSet = @import("font/FontSet.zig");
const EditKey = @import("Key.zig").Key;
const LineEdit = @import("LineEdit.zig");
const LogQueue = @import("LogQueue.zig");
const Scrollback = @import("Scrollback.zig");
const ScrollbackSelection = @import("ScrollbackSelection.zig");
const SmoothScroll = @import("SmoothScroll.zig");
const Ui = @import("Ui.zig");
const edit_line = @import("widgets/edit_line.zig");
const laid_out_text = @import("laid_out_text.zig");

const log = core.log;
const Color = renderer.DrawList.Color;
const Theme = @import("Theme.zig");

/// Owns its scrollback, history, and log queue; free with `deinit`. While
/// alive it is the logger's sink, so it must not move after `init`. Main
/// thread only.
pub const Console = @This();

/// What a key press asks of the console; the client maps its keys to these.
pub const Key = union(enum) {
    toggle,
    close,
    enter,
    history_older,
    history_newer,
    complete,
    page_up,
    page_down,
    /// Edits the input line, or selects and copies.
    edit: EditKey,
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

const lines_id = "console_lines";
const line_id = "console_line";
const input_id = "console_input";
const input_text_id = "console_input_text";

/// The `console_log_level` default: info, so debug noise stays out unless asked for.
const default_log_level: log.Level = .info;

gpa: std.mem.Allocator,
queue: LogQueue,
scrollback: Scrollback,
history: ConsoleHistory,
completion: Completion,
edit: LineEdit = .{},
/// In the scrollback; the input line's own is in `edit`. Only one of the two holds text.
selection: ScrollbackSelection = .{},
/// Where text is copied to and pasted from; set after `init` to share it with other programs.
clipboard: Clipboard = .none,
/// Pixels scrolled up from the newest line.
scroll: SmoothScroll = .{},
output: std.Io.Writer.Allocating,
/// Also receives command output when set (e.g. stdout), so it shows in a terminal too.
mirror: ?*std.Io.Writer = null,
is_open: bool = false,
/// The toggle key was just pressed, so the character it types is not wanted.
skips_text: bool = false,
/// From the last layout: the content's height, and how far it can scroll.
content_height: f32 = 0,
view_height: f32 = 0,
line_height: f32 = font_size,
/// How high each kept line is, by its number, and the first number that has none yet: about, until it was laid out.
heights: [scrollback_lines]f32 = undefined,
heights_end: u64 = 0,
/// What they are for, pixels.
heights_width: f32 = 0,
/// The numbers of the lines laid out last, and the one after them.
shown: [2]u64 = .{ 0, 0 },
message_buffer: [LogQueue.max_message_len]u8 = undefined,
line_buffer: [LogQueue.max_message_len + 32]u8 = undefined,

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
        .history_older => if (console.history.older(console.edit.text())) |line| console.edit.set(line),
        .history_newer => if (console.history.newer()) |line| console.edit.set(line),
        .complete => try console.complete(commands),
        .page_up => console.scrollBy(console.view_height / 2),
        .page_down => console.scrollBy(-console.view_height / 2),
        .edit => |edit_key| try console.handleEditKey(edit_key),
    }
}

/// While scrollback text is selected, copying and selecting all are about
/// it; every other key goes back to the input line.
fn handleEditKey(console: *Console, key: EditKey) std.mem.Allocator.Error!void {
    if (!console.selection.isEmpty(&console.scrollback)) switch (key) {
        .copy => return console.copyLines(),
        .select_all => return console.selection.selectAll(&console.scrollback),
        else => console.selection.clear(),
    };
    _ = console.edit.handleKey(key, console.clipboard);
}

fn copyLines(console: *Console) std.mem.Allocator.Error!void {
    const text = try console.selection.dupe(&console.scrollback, console.gpa);
    defer console.gpa.free(text);
    if (text.len > 0) _ = console.clipboard.write(text);
}

/// Types `utf8` at the caret.
pub fn handleText(console: *Console, utf8: []const u8) void {
    console.selection.clear();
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
pub fn declare(console: *Console, ui: *Ui, face: FontSet.FaceId) void {
    if (!console.is_open) return;
    const measured = ui.measure.measure(face, font_size, "0");
    console.line_height = measured.height;
    console.followContent(measured.width);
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
        .background_color = ui.theme.panel,
    })({
        console.declareLines(ui, font);
        zclay.UI()(.{ .layout = .{ .sizing = .{ .w = .grow, .h = .fixed(1) } }, .background_color = ui.theme.separator })({});
        console.declareInput(ui, face);
    });
}

/// Keeps the shown lines in place when lines arrive while scrolled up,
/// using the previous layout's sizes.
fn followContent(console: *Console, character_width: f32) void {
    const data = zclay.getScrollContainerData(.ID(lines_id));
    if (!data.found) return;
    const lines = &console.scrollback;
    var under: f32 = 0;
    var number = lines.dropped + lines.count;
    while (number > @max(console.shown[0], lines.dropped)) {
        number -= 1;
        if (number >= console.heights_end) continue;
        const height = &console.heights[@intCast(number % scrollback_lines)];
        const line = zclay.getElementData(.IDI(line_id, @truncate(number)));
        if (number < console.shown[1] and line.found) {
            // What lies under the view does not move it.
            if (under + height.* <= console.scroll.position) console.scroll.shift(line.bounding_box.height - height.*);
            height.* = line.bounding_box.height;
        }
        under += height.*;
    }
    const width = data.scroll_container_dimensions.w;
    const is_wider = width != console.heights_width;
    if (is_wider) console.heights_end = 0;
    console.heights_width = width;
    var arrived: f32 = 0;
    for (@max(console.heights_end, lines.dropped)..lines.dropped + lines.count) |new| {
        const text = lines.get(@intCast(new - lines.dropped)).text;
        const rows = @ceil(@as(f32, @floatFromInt(text.len)) * character_width / @max(width, 1));
        const height = @max(rows, 1) * console.line_height;
        console.heights[@intCast(new % scrollback_lines)] = height;
        arrived += height;
    }
    console.heights_end = lines.dropped + lines.count;
    if (console.scroll.target > 0 and !is_wider) console.scroll.shift(arrived);
    console.content_height = 0;
    for (0..lines.count) |i| console.content_height += console.heightOf(i);
    console.view_height = data.scroll_container_dimensions.h;
    console.scroll.clamp(console.content_height - console.view_height);
}

/// Of the `index`th line, pixels.
fn heightOf(console: *const Console, index: usize) f32 {
    return console.heights[@intCast((console.scrollback.dropped + index) % scrollback_lines)];
}

/// The lines to lay out, by index, and how high the ones before and after them are. All of them would be more
/// words than Clay has room for, and slow.
const Window = struct { first: usize, end: usize, over: f32 = 0, under: f32 = 0 };

fn window(console: *const Console) Window {
    const count = console.scrollback.count;
    // Not known yet how much fits: the newest.
    if (console.view_height <= 0) return .{ .first = count -| first_lines, .end = count };
    var found: Window = .{ .first = count, .end = count };
    // As much again as is seen on both sides, for what is not as high as it was taken to be.
    const low = console.scroll.position - console.view_height;
    const high = console.scroll.position + 2 * console.view_height;
    var at: f32 = 0;
    while (found.first > 0 and at < high) {
        found.first -= 1;
        at += console.heightOf(found.first);
        if (at >= low) continue;
        found.end = found.first;
        found.under = at;
    }
    for (0..found.first) |i| found.over += console.heightOf(i);
    return found;
}

/// Lines laid out in the first frame.
const first_lines = 64;

fn spacer(height: f32) void {
    if (height > 0) zclay.UI()(.{ .layout = .{ .sizing = .{ .w = .grow, .h = .fixed(height) } } })({});
}

fn declareLines(console: *Console, ui: *Ui, font: u16) void {
    _ = ui.press(.ID(lines_id));
    const lines = &console.scrollback;
    const shown = console.window();
    console.shown = .{ lines.dropped + shown.first, lines.dropped + shown.end };
    zclay.UI()(.{
        .id = .ID(lines_id),
        .layout = .{
            .direction = .top_to_bottom,
            .sizing = .grow,
            .child_alignment = .{ .y = .bottom },
        },
        .clip = .{
            .horizontal = true,
            .vertical = true,
            // Whole pixels, so the lines do not shimmer as they ease.
            .child_offset = .{ .x = 0, .y = @round(console.scroll.position) },
        },
    })({
        spacer(shown.over);
        for (shown.first..shown.end) |i| {
            const line = lines.get(i);
            ui.highlight(null, console.selection.inLine(lines, i));
            zclay.UI()(.{ .id = .IDI(line_id, @truncate(lines.dropped + i)), .layout = .{ .sizing = .{ .w = .grow, .h = .fit } } })({
                zclay.text(line.text, .{ .font_id = font, .font_size = font_size, .color = colorOf(&ui.theme, line.kind) });
            });
        }
        spacer(shown.under);
    });
}

fn declareInput(console: *Console, ui: *Ui, face: FontSet.FaceId) void {
    const element: zclay.ElementId = .ID(input_id);
    const text_element: zclay.ElementId = .ID(input_text_id);
    const look: edit_line.Style = .{
        .text = .{ .face = face, .size = font_size, .color = colorOf(&ui.theme, .input) },
        .caret = ui.theme.caret,
        .caret_width = caret_width,
        .z_index = 101,
    };
    if (edit_line.view(text_element, look.text)) |view| {
        if (ui.press(element)) {
            console.selection.clear();
            edit_line.press(ui, &console.edit, view);
        } else if (ui.isActive(element)) edit_line.drag(ui, &console.edit, view);
    }
    zclay.UI()(.{ .id = element, .layout = .{ .sizing = .{ .w = .grow, .h = .fit } } })({
        zclay.text(prompt, .{ .font_id = Ui.fontId(face), .font_size = font_size, .color = colorOf(&ui.theme, .input), .wrap_mode = .none });
        edit_line.draw(ui, text_element, &console.edit, look);
    });
}

/// Selects scrollback text with the pointer, on the layout `ui` just
/// finished, scrolling while the pointer is past an edge. Call once per
/// frame, after `ui.end`; it shows from the next frame on.
pub fn selectWithPointer(console: *Console, ui: *const Ui) void {
    const element: zclay.ElementId = .ID(lines_id);
    if (!console.is_open or !ui.isActive(element)) return;
    const pointer = ui.input.pointer orelse return;
    const view = zclay.getElementData(element);
    if (!view.found) return;
    const top = view.bounding_box.y;
    const bottom = top + view.bounding_box.height;
    const y = std.math.clamp(pointer[1], top, bottom);
    console.scrollBy((y - pointer[1]) * ui.theme.drag_scroll_rate * ui.input.dt);
    const position = console.positionAt(ui, .{ pointer[0], y }, view.bounding_box);
    if (ui.pressed) {
        console.selection.clear();
        console.edit.dropSelection();
        if (position) |p| console.selection.press(&console.scrollback, p, ui.pressUnit());
    } else if (position) |p| console.selection.drag(&console.scrollback, p);
}

/// The place in the scrollback nearest to `point`, among the rows showing in
/// `view`; null when none do. Right of `view` is a row's end, which may be hidden.
fn positionAt(console: *const Console, ui: *const Ui, point: [2]f32, view: zclay.BoundingBox) ?ScrollbackSelection.Position {
    var nearest: ?ScrollbackSelection.Position = null;
    var nearest_distance = std.math.inf(f32);
    for (ui.commands) |*command| {
        const row = laid_out_text.row(command) orelse continue;
        const row_bottom = row.box.y + row.box.height;
        if (row_bottom <= view.y or row.box.y >= view.y + view.height) continue;
        const distance = @max(row.box.y - point[1], point[1] - row_bottom, 0);
        if (distance >= nearest_distance) continue;
        const start = console.scrollback.find(row.text) orelse continue;
        const past_edge = point[0] >= view.x + view.width;
        const offset = if (past_edge) row.text.len else ui.measure.offsetAt(row.face, row.size, row.text, point[0] - row.box.x);
        nearest_distance = distance;
        nearest = .{ .line = start.line, .offset = start.offset + offset };
    }
    return nearest;
}

fn colorOf(theme: *const Theme, kind: Scrollback.Kind) Color {
    return switch (kind) {
        .input => theme.text_typed,
        .output => theme.text,
        .debug, .info => theme.text_dim,
        .warn => theme.text_warning,
        .err => theme.text_invalid,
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

const testing = std.testing;
const TestUi = @import("widgets/TestUi.zig");

const repeated_words = blk: {
    var words: [60][5]u8 = @splat("word ".*);
    const flat: *const [300]u8 = @ptrCast(&words);
    break :blk flat.*;
};

/// A console laid out without drawing, driven by its keys and the pointer.
const TestConsole = struct {
    fixture: TestUi = undefined,
    console: Console = undefined,
    clipboard: Clipboard.Fake = .{},
    cvars: core.CvarRegistry = undefined,
    commands: core.CommandRegistry = undefined,

    fn init(t: *TestConsole) !void {
        t.* = .{};
        try t.fixture.init();
        errdefer t.fixture.deinit();
        try t.console.init(testing.allocator);
        t.console.clipboard = t.clipboard.clipboard();
        t.console.is_open = true;
        t.cvars = .init(testing.allocator);
        t.commands = .init(testing.allocator, &t.cvars);
    }

    fn deinit(t: *TestConsole) void {
        t.commands.deinit();
        t.cvars.deinit();
        t.console.deinit();
        t.fixture.deinit();
    }

    fn declareScene(console: *Console, ui: *Ui) void {
        console.declare(ui, ui.face);
    }

    fn frame(t: *TestConsole, input: Ui.Input) void {
        t.fixture.frame(input, &t.console, declareScene);
        t.console.selectWithPointer(&t.fixture.ui);
    }

    fn drag(t: *TestConsole, from: [2]f32, to: [2]f32) void {
        t.frame(.{ .pointer = from, .pointer_down = true });
        t.frame(.{ .pointer = to, .pointer_down = true });
        t.frame(.{ .pointer = to, .dt = 1 });
    }

    fn key(t: *TestConsole, edit_key: EditKey) !void {
        try t.console.handleKey(.{ .edit = edit_key }, &t.commands);
    }

    /// The point between the characters of the row showing `text`, `offset` bytes in.
    fn pointIn(t: *TestConsole, text: []const u8, offset: usize) ![2]f32 {
        for (t.fixture.ui.commands) |*command| {
            const row = laid_out_text.row(command) orelse continue;
            if (!std.mem.startsWith(u8, row.text, text)) continue;
            const before = t.fixture.ui.measure.measure(row.face, row.size, row.text[0..offset]).width;
            return .{ row.box.x + before, row.box.y + row.box.height / 2 };
        }
        return error.TextNotShown;
    }
};

test "log lines are selected with the pointer, past the right edge to their hidden end, and copied" {
    var t: TestConsole = undefined;
    try t.init();
    defer t.deinit();
    const long = repeated_words ++ "last";
    for ([_][]const u8{ "first \u{3b1}\u{3b2}", "", "second line", long }) |line| try t.console.scrollback.append(.output, line);
    t.frame(.{});
    t.frame(.{});

    t.drag(try t.pointIn("second", 6), try t.pointIn("first", 8));
    try t.key(.copy);
    try testing.expectEqualStrings("\u{3b2}\n\nsecond", t.clipboard.text());

    const long_y = (try t.pointIn("word", 0))[1];
    t.drag(try t.pointIn("second", 7), .{ 700, long_y });
    try t.key(.copy);
    try testing.expect(std.mem.startsWith(u8, t.clipboard.text(), "line\nword word"));
    try testing.expect(t.clipboard.len < 100);
    t.drag(try t.pointIn("second", 7), .{ 1279, long_y });
    try t.key(.copy);
    try testing.expectEqualStrings("line\n" ++ long, t.clipboard.text());

    try t.key(.select_all);
    try t.key(.copy);
    try testing.expectEqualStrings("first \u{3b1}\u{3b2}\n\nsecond line\n" ++ long, t.clipboard.text());
}

test "only lines near the view are laid out, and those in it stay in place while others arrive" {
    var t: TestConsole = undefined;
    try t.init();
    defer t.deinit();
    var buffer: [400]u8 = undefined;
    for (0..scrollback_lines + 40) |i| try t.console.scrollback.append(.output, try std.fmt.bufPrint(&buffer, "line {d} {s}", .{ i, repeated_words[0 .. i % 7 * 40] }));
    for (0..3) |_| t.frame(.{ .dt = 1 });
    _ = try t.pointIn("line 551 ", 0);
    try testing.expectError(error.TextNotShown, t.pointIn("line 300 ", 0));
    try testing.expect(!t.fixture.ui.text_full);
    // Up to about the middle.
    for (0..8) |_| {
        t.console.handleWheel(20);
        t.console.scroll.update(1);
        t.frame(.{ .dt = 1 });
    }
    for (0..4) |_| t.frame(.{ .dt = 1 });
    const view = zclay.getElementData(.ID(lines_id)).bounding_box;
    const seen = for (0..scrollback_lines + 40) |i| {
        const point = t.pointIn(try std.fmt.bufPrint(&buffer, "line {d} ", .{i}), 0) catch continue;
        if (point[1] > view.y + view.height / 2) break .{ i, point[1] };
    } else return error.TestUnexpectedResult;
    try testing.expect(seen[0] > 60 and seen[0] < 500);
    for (0..5) |_| {
        try t.console.scrollback.append(.output, "more");
        t.frame(.{ .dt = 1 });
    }
    t.frame(.{ .dt = 1 });
    try testing.expectApproxEqAbs(seen[1], (try t.pointIn(try std.fmt.bufPrint(&buffer, "line {d} ", .{seen[0]}), 0))[1], 1);
}

test "typing goes back to the input line, whose selection and the log's exclude each other" {
    var t: TestConsole = undefined;
    try t.init();
    defer t.deinit();
    try t.console.scrollback.append(.output, "from the log");
    t.console.handleText("typed here");
    t.frame(.{});
    t.frame(.{});
    try t.key(.select_all);
    t.drag(try t.pointIn("from", 0), try t.pointIn("from", 4));
    try testing.expectEqualStrings("", t.console.edit.selectedText());
    try t.key(.copy);
    try testing.expectEqualStrings("from", t.clipboard.text());

    t.drag(try t.pointIn("typed", 0), try t.pointIn("typed", 5));
    try testing.expect(t.console.selection.isEmpty(&t.console.scrollback));
    try t.key(.cut);
    try testing.expectEqualStrings("typed", t.clipboard.text());
    try testing.expectEqualStrings(" here", t.console.edit.text());

    t.drag(try t.pointIn("from", 0), try t.pointIn("from", 4));
    t.console.handleText("x");
    try testing.expect(t.console.selection.isEmpty(&t.console.scrollback));
}

test "an input line too long for the screen keeps its caret on it" {
    var t: TestConsole = undefined;
    try t.init();
    defer t.deinit();
    const filler: [400]u8 = @splat('w');
    t.console.handleText(&filler);
    t.frame(.{});
    t.frame(.{});
    try testing.expect(t.console.edit.scroll > 0);
    const caret_x = t.fixture.ui.measure.measure(t.fixture.ui.face, font_size, &filler).width - @round(t.console.edit.scroll);
    const box = zclay.getElementData(.ID(input_text_id)).bounding_box;
    try testing.expect(caret_x >= 0 and caret_x + caret_width <= box.width);
}
