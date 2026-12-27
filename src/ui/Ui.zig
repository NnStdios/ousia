//! One Clay layout instance: feeds it each frame's input, measures its text
//! with `TextMeasure`, tracks which widget holds the pointer, the keyboard,
//! and the open drop-down, and hands the finished layout to `clay_render`.
//!
//! A frame is `begin`, then element declarations (the widgets in
//! `widgets.zig`, or zclay's `UI()` and `text`), then `end`. Colours given
//! to Clay are `DrawList` colours (linear RGBA 0..1), not Clay's usual
//! 0..255, and a text element's `font_id` is a `FontSet.FaceId` (see `fontId`).
//!
//! Hover and clicks use the previous frame's layout, as Clay's hover does.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const zclay = @import("zclay");
const FontSet = @import("font/FontSet.zig");
const GlyphAtlas = @import("font/GlyphAtlas.zig");
const Shaper = @import("font/Shaper.zig");
const TextMeasure = @import("font/TextMeasure.zig");
const LineEdit = @import("LineEdit.zig");
const Clipboard = @import("Clipboard.zig");
const TextSelection = @import("TextSelection.zig");
const ClippedText = @import("ClippedText.zig");
const CustomElement = @import("CustomElement.zig").CustomElement;
const Theme = @import("Theme.zig");
const clay_render = @import("clay_render.zig");
const laid_out_text = @import("laid_out_text.zig");

const log = core.log;

/// Owns Clay's memory and context; free with `deinit`. Must not move after
/// `init`, since Clay keeps a pointer to it. Main thread only.
pub const Ui = @This();

/// A key press the UI acts on; the client maps its keys to these.
pub const Key = @import("Key.zig").Key;

/// One frame's input, in content pixels (`Renderer.contentSize`).
pub const Input = struct {
    /// Where the cursor is; null when it is hidden or outside the content
    /// area (on the black bars, or outside the window).
    pointer: ?[2]f32 = null,
    /// Whether the primary button (mouse1) is held.
    pointer_down: bool = false,
    /// Wheel notches turned this frame; positive `y` is away from the user
    /// (scrolls up), positive `x` to the right.
    wheel: [2]f32 = .{ 0, 0 },
    /// Text typed this frame, UTF-8; must stay valid until `end`.
    text: []const u8 = "",
    /// Keys pressed this frame, repeats included, in order; must stay valid until `end`.
    keys: []const Key = &.{},
    /// Seconds since the previous frame.
    dt: f32 = 0,
};

/// Names a widget across frames. Widgets in a list share a name and differ
/// by `index`. Two widgets on screen at once must not share an id.
pub const Id = struct {
    /// Must stay valid until `end`.
    name: []const u8,
    index: u32 = 0,

    /// The Clay element the widget is drawn as.
    pub fn element(id: Id) zclay.ElementId {
        return .IDI(id.name, id.index);
    }
};

/// An id for a part of the element `parent`, unique to it. (zclay's
/// `localID` hashes with the open element's parent instead, so it only
/// works inside the part's own declaration.)
pub fn childId(parent: zclay.ElementId, name: []const u8, index: u32) zclay.ElementId {
    return zclay.cdefs.Clay__HashString(.fromSlice(name), index, parent.id);
}

/// Bytes of text widgets can format per frame (`print`).
const frame_text_size = 16 * 1024;
/// Clipped texts widgets can show per frame (`clippedText`).
const clipped_texts_max = 512;
/// Selected pieces of text shown per frame (`highlight`).
const highlights_max = 1024;

/// Where the pointer is put when there is none, so nothing is hovered.
/// Measuring all texts anew costs one frame a little, so not often; it takes far longer to run out of room.
const text_frames_max = 1 << 14;

const no_pointer: zclay.Vector2 = .{ .x = -1e9, .y = -1e9 };

gpa: std.mem.Allocator,
memory: []u8,
context: *zclay.Context,
/// The layout this one is declared in the middle of, which `endLayout` goes on with.
outer_context: ?*zclay.Context = null,
measure: TextMeasure,
/// Where layout and text time is reported; set after `init` to measure it.
probe: core.FrameProfile.Probe = .{},
theme: Theme = .{},
/// Where text is copied to and pasted from; set after `init` to share it with other programs.
clipboard: Clipboard = .none,
/// The face widgets draw their text in.
face: FontSet.FaceId,
/// The current frame's input, for widgets to read between `begin` and `end`.
input: Input = .{},
/// The current frame's layout size, in content pixels.
size: renderer.scaling.Size = .{ .width = 0, .height = 0 },
/// The primary button went down this frame, over the content area.
pressed: bool = false,
/// The primary button came up this frame.
released: bool = false,
was_down: bool = false,
/// The press this frame, or the last one, is the second of a double click.
double_pressed: bool = false,
/// Where and how long ago the primary button last went down.
press_point: [2]f32 = .{ 0, 0 },
press_seconds: f32 = std.math.inf(f32),
/// The element the primary button went down on keeps the pointer until
/// it comes up, so a slider keeps dragging off its track.
active: ?u32 = null,
/// The field that takes typed text and keys.
focus: ?u32 = null,
/// The field a press this frame moves focus to, with its text; applied at
/// `end`, so the field losing focus still sees the press and commits.
focus_request: ?u32 = null,
focus_request_text: LineEdit = .{},
/// The focused field's text while it is edited.
edit: LineEdit = .{},
/// The selection in text that is not a field, such as a label.
selected: TextSelection = .{},
/// Frames since the text sizes Clay keeps were forgotten, and whether it had no room for one.
text_frames: u32 = 0,
text_full: bool = false,
/// The last finished layout; valid from `endLayout` until the next `begin`.
commands: []const zclay.RenderCommand = &.{},
/// The drop-down whose list is open.
popup: ?u32 = null,
/// What `popup` becomes at `end` when the button went down this frame;
/// a press nothing asks to keep closes the list.
popup_request: ?u32 = null,
/// The element a tooltip waits on, and for how long the pointer has rested on it.
hover_target: ?u32 = null,
hover_seconds: f32 = 0,
hover_seen: bool = false,
/// The overflowing text that slides while hovered, and for how long it has.
text_scroll_target: ?u32 = null,
text_scroll_seconds: f32 = 0,
text_scroll_seen: bool = false,
frame_text: [frame_text_size]u8 = undefined,
frame_text_used: usize = 0,
clipped_texts: [clipped_texts_max]CustomElement = undefined,
clipped_texts_used: usize = 0,
highlights: [highlights_max]laid_out_text.Highlight = undefined,
highlights_used: usize = 0,

/// A layout instance that measures and draws text through `shaper`, which
/// must outlive it, with widget text in `face`.
pub fn init(ui: *Ui, gpa: std.mem.Allocator, shaper: *Shaper, face: FontSet.FaceId) std.mem.Allocator.Error!void {
    const memory = try gpa.alloc(u8, zclay.minMemorySize());
    // Clay makes a new context the current one.
    const outer_context = currentContext();
    defer if (outer_context) |context| setCurrentContext(context);
    ui.* = .{
        .gpa = gpa,
        .memory = memory,
        .context = zclay.initialize(.init(memory), .{ .w = 0, .h = 0 }, .{ .error_handler_function = noteClayError, .user_data = ui }),
        .measure = .{ .shaper = shaper },
        .face = face,
    };
    zclay.setMeasureTextFunction(*Ui, ui, measureText);
    // Clay culls a clip's start off screen but never its end, which unbalances
    // nested clips; `clay_render` culls instead.
    zclay.setCullingEnabled(false);
}

/// Frees Clay's memory, and stops Clay pointing at it if it is current.
pub fn deinit(ui: *Ui) void {
    // Clay reads the current context even to size the next one (`minMemorySize`).
    if (currentContext() == ui.context) setCurrentContext(null);
    ui.gpa.free(ui.memory);
}

// Clay's current context may be NULL, but zclay declares these non-optional.
const currentContext = @extern(*const fn () callconv(.c) ?*zclay.Context, .{ .name = "Clay_GetCurrentContext" });
const setCurrentContext = @extern(*const fn (?*zclay.Context) callconv(.c) void, .{ .name = "Clay_SetCurrentContext" });

/// The `font_id` Clay text elements use to draw with `face`.
pub fn fontId(face: FontSet.FaceId) u16 {
    return @backingInt(face);
}

/// Forgets cached text sizes and shapes; call when a face's font changes
/// or a face is added, since text measured before may now be a different size.
pub fn fontsChanged(ui: *Ui) void {
    ui.measure.shaper.fontsChanged();
    const outer_context = currentContext();
    defer setCurrentContext(outer_context);
    zclay.setCurrentContext(ui.context);
    zclay.resetMeasureTextCache();
}

/// Starts a frame laid out in `size` content pixels. Declare elements
/// between this and `end`. Another instance's whole frame may be declared in between.
pub fn begin(ui: *Ui, size: renderer.scaling.Size, input: Input) void {
    ui.outer_context = currentContext();
    zclay.setCurrentContext(ui.context);
    ui.was_down = ui.input.pointer_down;
    ui.input = input;
    ui.size = size;
    ui.pressed = input.pointer_down and !ui.was_down and input.pointer != null;
    ui.released = !input.pointer_down and ui.was_down;
    ui.notePress();
    ui.focus_request = null;
    ui.popup_request = null;
    if (ui.hover_seen) ui.hover_seconds += input.dt else ui.hover_target = null;
    ui.hover_seen = false;
    if (ui.text_scroll_seen) ui.text_scroll_seconds += input.dt else ui.text_scroll_target = null;
    ui.text_scroll_seen = false;
    ui.frame_text_used = 0;
    ui.clipped_texts_used = 0;
    ui.highlights_used = 0;
    ui.commands = &.{};
    zclay.setLayoutDimensions(.{ .w = @floatFromInt(size.width), .h = @floatFromInt(size.height) });
    const pointer: zclay.Vector2 = if (input.pointer) |p| .{ .x = p[0], .y = p[1] } else no_pointer;
    zclay.setPointerState(pointer, input.pointer_down and input.pointer != null);
    // Scroll areas ease the wheel themselves (`widgets.scrollArea`), so Clay gets none.
    zclay.updateScrollContainers(false, .{ .x = 0, .y = 0 }, input.dt);
    ui.forgetOldTexts();
    zclay.beginLayout();
}

/// Clay keeps the size of every text and loses track of some that are gone, so with texts that change
/// every frame it runs out of room after a while, and then lays out what it cannot measure as nothing.
fn forgetOldTexts(ui: *Ui) void {
    ui.text_frames += 1;
    if (!ui.text_full and ui.text_frames < text_frames_max) return;
    zclay.resetMeasureTextCache();
    ui.text_frames = 0;
    ui.text_full = false;
}

/// Tells a double click from two presses, by their time and distance.
fn notePress(ui: *Ui) void {
    ui.press_seconds += ui.input.dt;
    if (!ui.pressed) return;
    const point = ui.input.pointer.?; // `pressed` needs a pointer
    const distance = std.math.hypot(point[0] - ui.press_point[0], point[1] - ui.press_point[1]);
    const near = ui.press_seconds <= ui.theme.double_click_seconds and distance <= ui.theme.double_click_distance;
    ui.double_pressed = near and !ui.double_pressed;
    ui.press_point = point;
    ui.press_seconds = 0;
}

/// Finishes the frame's layout and adds it to `list`. Strings given to
/// text elements must stay valid until this returns.
pub fn end(ui: *Ui, list: *renderer.DrawList, gfx: *renderer.Renderer, atlas: *GlyphAtlas) GlyphAtlas.Error!void {
    const area: renderer.DrawList.Rect = .{ .x = 0, .y = 0, .width = @floatFromInt(ui.size.width), .height = @floatFromInt(ui.size.height) };
    const layout_started = ui.probe.start();
    const commands = ui.endLayout();
    ui.probe.stop(.clay_layout, layout_started);
    const render_started = ui.probe.start();
    defer ui.probe.stop(.clay_render, render_started);
    try clay_render.draw(commands, area, list, gfx, atlas, ui.measure.shaper, ui.theme.corner_power, .{
        .parts = ui.highlights[0..ui.highlights_used],
        .color = ui.theme.selection,
    });
}

/// Finishes the frame's layout and applies what this frame's presses
/// changed, without drawing. `end` calls it; tests call it alone.
pub fn endLayout(ui: *Ui) []zclay.RenderCommand {
    std.debug.assert(zclay.getCurrentContext() == ui.context);
    const commands = zclay.endLayout();
    ui.commands = commands;
    if (!ui.input.pointer_down) ui.active = null;
    if (ui.pressed) {
        ui.popup = ui.popup_request;
        if (ui.focus_request != ui.focus) {
            ui.focus = ui.focus_request;
            if (ui.focus != null) ui.edit = ui.focus_request_text;
        }
    }
    ui.selected.update(ui);
    setCurrentContext(ui.outer_context);
    return commands;
}

/// Whether the pointer is over `element`, in the previous frame's layout.
pub fn pointerOver(ui: *const Ui, element: zclay.ElementId) bool {
    return ui.input.pointer != null and zclay.pointerOver(element);
}

/// Whether `element` should look hovered: the pointer is over it, and no
/// other element holds the pointer.
pub fn hovered(ui: *const Ui, element: zclay.ElementId) bool {
    return ui.pointerOver(element) and (ui.active == null or ui.active == element.id);
}

/// True when the primary button went down over `element` this frame, which
/// then holds the pointer until release.
pub fn press(ui: *Ui, element: zclay.ElementId) bool {
    if (!ui.pressed or !ui.pointerOver(element)) return false;
    ui.active = element.id;
    return true;
}

/// Whether `element` holds the pointer: the button went down on it and is
/// still held, or came up this frame.
pub fn isActive(ui: *const Ui, element: zclay.ElementId) bool {
    return ui.active == element.id;
}

/// Whether `element` was clicked this frame: the button went down on it
/// and came up over it.
pub fn clicked(ui: *const Ui, element: zclay.ElementId) bool {
    return ui.released and ui.isActive(element) and ui.pointerOver(element);
}

/// Whether `element` is the field that takes typed text and keys.
pub fn hasFocus(ui: *const Ui, element: zclay.ElementId) bool {
    return ui.focus == element.id;
}

/// Asks for `element` to take focus at `end`, starting from `text`. Call
/// on the press that focuses it.
pub fn requestFocus(ui: *Ui, element: zclay.ElementId, text: []const u8) void {
    ui.focus_request = element.id;
    if (ui.focus != element.id) ui.focus_request_text.set(text);
}

/// Seconds the text `element` has been sliding, starting from 0 on the
/// first frame it asks; one text slides at a time, and the first to ask wins.
pub fn textScrollSeconds(ui: *Ui, element: zclay.ElementId) ?f32 {
    if (ui.text_scroll_seen and ui.text_scroll_target != element.id) return null;
    if (ui.text_scroll_target != element.id) {
        ui.text_scroll_target = element.id;
        ui.text_scroll_seconds = 0;
    }
    ui.text_scroll_seen = true;
    return ui.text_scroll_seconds;
}

/// The wheel's vertical notches this frame, taken so that only one scroll
/// area moves; 0 once taken.
pub fn takeWheel(ui: *Ui) f32 {
    defer ui.input.wheel[1] = 0;
    return ui.input.wheel[1];
}

/// Text formatted into memory that lasts until the next `begin`, for
/// labels; "..." when the frame's text memory is full.
pub fn print(ui: *Ui, comptime format: []const u8, args: anytype) []const u8 {
    const printed = std.fmt.bufPrint(ui.frame_text[ui.frame_text_used..], format, args) catch return "...";
    ui.frame_text_used += printed.len;
    return printed;
}

/// A copy of `text` in memory that lasts until the next `begin`, for a
/// Clay custom element to point at; null when the frame's room is used up.
pub fn clippedText(ui: *Ui, text: ClippedText) ?*const CustomElement {
    if (ui.clipped_texts_used == clipped_texts_max) return null;
    const slot = &ui.clipped_texts[ui.clipped_texts_used];
    slot.* = .{ .clipped_text = text };
    ui.clipped_texts_used += 1;
    return slot;
}

/// Draws `text` as selected this frame, wherever the string it is a part of
/// shows, or only in the element with id `id`. Ignored when the frame's room is used up.
pub fn highlight(ui: *Ui, id: ?u32, text: []const u8) void {
    if (text.len == 0 or ui.highlights_used == highlights_max) return;
    ui.highlights[ui.highlights_used] = .{ .id = id, .text = text };
    ui.highlights_used += 1;
}

/// What a press this frame selects before any dragging.
pub fn pressUnit(ui: *const Ui) LineEdit.Unit {
    return if (ui.double_pressed) .word else .character;
}

fn measureText(utf8: []const u8, config: *zclay.TextElementConfig, ui: *Ui) zclay.Dimensions {
    const size = ui.measure.measure(@fromBackingInt(config.font_id), config.font_size, utf8);
    return .{ .w = size.width, .h = size.height };
}

fn noteClayError(data: zclay.ErrorData) callconv(.c) void {
    const ui: *Ui = @ptrCast(@alignCast(data.user_data.?)); // `init` gives it
    ui.text_full = true;
    const message = data.error_text.chars[0..@intCast(data.error_text.length)];
    log.warn(.ui, "layout: {t}: {s}", .{ data.error_type, message });
}

test "a frame of another instance fits inside a frame, each with its own presses" {
    const TestUi = @import("widgets/TestUi.zig");
    const button = @import("widgets/button.zig").button;
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    const outer = &fixture.ui;
    var inner: Ui = undefined;
    try inner.init(std.testing.allocator, outer.measure.shaper, outer.face);
    defer inner.deinit();
    const size: renderer.scaling.Size = .{ .width = 400, .height = 300 };
    var outer_clicks: u32 = 0;
    var inner_clicks: u32 = 0;
    for ([_]bool{ false, false, true, false }) |down| {
        outer.begin(size, .{});
        inner.begin(size, .{ .pointer = .{ 5, 5 }, .pointer_down = down });
        if (button(&inner, .{ .name = "same" }, "inner")) inner_clicks += 1;
        _ = inner.endLayout();
        if (button(outer, .{ .name = "same" }, "outer")) outer_clicks += 1;
        _ = outer.endLayout();
    }
    try std.testing.expectEqual(1, inner_clicks);
    try std.testing.expectEqual(0, outer_clicks);
}

test "texts that change every frame never run it out of room" {
    const TestUi = @import("widgets/TestUi.zig");
    var fixture: TestUi = undefined;
    try fixture.init();
    defer fixture.deinit();
    const ui = &fixture.ui;
    var texts: [400][24]u8 = undefined;
    for (0..200) |frame| {
        ui.begin(.{ .width = 400, .height = 300 }, .{});
        for (&texts, 0..) |*text, i| {
            zclay.text(std.fmt.bufPrint(text, "{d} of {d}", .{ frame * texts.len + i, frame }) catch unreachable, .{ .font_id = fontId(ui.face), .font_size = 16, .wrap_mode = .none }); // both fit
        }
        const commands = ui.endLayout();
        try std.testing.expectEqual(texts.len, commands.len);
        // Whatever ran out in this frame is there again in the next.
        for (commands) |command| if (!ui.text_full) try std.testing.expect(command.bounding_box.width > 0);
    }
}
