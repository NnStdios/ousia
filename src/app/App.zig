//! A game's shell. The game owns its loop and asks this for each part of the
//! frame: `beginFrame`, then the game's ticks and drawing, `beginUi`, the
//! game's UI, and `endFrame`.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const renderer = @import("renderer");
const ui = @import("ui");
const Bindings = @import("Bindings.zig");
const DataFolders = @import("DataFolders.zig");
const Fonts = @import("Fonts.zig");
const UiInput = @import("UiInput.zig");
const console_keys = @import("console_keys.zig");
const user_config = @import("user_config.zig");
const video_cvars = @import("video_cvars.zig");

const log = core.log;

/// Must not move after `init`, as its parts point at each other. Main thread only.
pub const App = @This();

/// Run at startup when present in the game tree, after the saved settings.
pub const autoexec_path = "autoexec.cfg";

pub const Config = struct {
    /// Whose per-user folder holds the settings and caches.
    user_data: platform.paths.App,
    /// How the window opens before the player has changed anything.
    window: platform.Window.Config,
    scaling: renderer.scaling.Scaling = .{},
    /// What each frame starts from.
    clear_color: renderer.DrawList.Color = .{ 0, 0, 0, 1 },
    /// Console lines in the game tree, run by `start` before the saved settings.
    default_config: ?[]const u8 = null,
    /// `start` warms up the standard frame. Turn off when the game puts its
    /// frames together itself, and give `warmUp` those.
    warm_up_standard: bool = true,
    /// Who makes the renderer's Vulkan objects, such as `app_vr.host`; null is the renderer itself.
    vulkan_host: ?renderer.VulkanHost = null,
};

/// What `init` can fail with; the reason is logged.
pub const InitError = DataFolders.Error || Fonts.Error || core.CvarRegistry.Error || core.CommandRegistry.Error ||
    platform.Window.Error || platform.VulkanLibrary.Error || renderer.Renderer.Error || renderer.Renderer.DrawError;

pub const StartError = error{DuplicateName} || renderer.Renderer.DrawError;

/// What `warmUp` can fail with; the reason is logged.
pub const WarmUpError = renderer.Renderer.DrawError;

pub const EndFrameError = ui.GlyphAtlas.Error || renderer.Renderer.DrawError;

/// One pass of the game's loop.
pub const Frame = struct {
    /// Since the last frame.
    elapsed_ns: u64,
    /// `elapsed_ns` in seconds.
    dt: f32,
};

gpa: std.mem.Allocator,
io: std.Io,
config: Config,
console: ui.Console,
folders: DataFolders,
/// From `init` until `start` applies it.
saved_config: ?[]u8,
window: platform.Window,
vulkan_library: platform.VulkanLibrary,
gfx: renderer.Renderer,
/// What `endFrame` draws, emptied by `beginFrame`, which also moves its
/// `time_seconds` on. The UI goes on top.
draw_list: renderer.DrawList,
/// Add passes between `beginFrame` and `endFrame` to say how `draw_list`, and
/// anything else, makes a frame; `endFrame` fills in the UI before any pass
/// is drawn. Empty is `renderer.passes.standard`.
passes: renderer.Frame,
/// Register the game's own before `start`.
cvars: core.CvarRegistry,
/// Register the game's own before `start`.
commands: core.CommandRegistry,
bindings: Bindings,
console_exec: core.ConsoleExec,
stdout_buffer: [4096]u8,
stdout: std.Io.File.Writer,
fonts: Fonts,
layout: ui.Ui,
/// Off until `setEnabled`, which may be called only between `endFrame` and `beginFrame`.
profile: core.FrameProfile,
ui_input: UiInput,
/// Lays the game out in this many pixels, in place of what the `content_*` cvars say, fitted into the
/// window with bars. For a game shown somewhere other than the window, whose shape then says nothing.
content_size: ?renderer.scaling.Size,
/// What happened since the last frame, until the next `beginFrame`.
events: std.ArrayList(platform.InputEvent),
/// Starts with the first frame, so the game's own loading is no part of it.
clock: ?platform.Clock,
frame: Frame,
/// The game hides the cursor and takes raw mouse motion, except while the console is open.
capture_mouse: bool,
/// The game wants typed text. The console gets it whenever open.
text_input: bool,
/// What the window was last told.
text_input_active: bool,
/// Set it to end the loop.
quit: bool,
started: std.Io.Timestamp,
window_created: std.Io.Timestamp,
first_frame: std.Io.Timestamp,

/// Opens the window, and shows a cleared frame before anything slow. `gpa`
/// must be thread-safe, `io` usable from any thread, and what `config` points
/// at outlive the app.
pub fn init(app: *App, gpa: std.mem.Allocator, io: std.Io, config: Config) InitError!void {
    app.started = .now(io, .awake);
    log.init(io);
    app.gpa = gpa;
    app.io = io;
    app.config = config;
    app.profile = .{};
    app.ui_input = .{};
    app.content_size = null;
    app.events = .empty;
    app.frame = .{ .elapsed_ns = 0, .dt = 0 };
    app.clock = null;
    app.text_input_active = false;
    app.capture_mouse = false;
    app.text_input = false;
    app.quit = false;
    // First, so the console's scrollback holds every startup entry.
    try app.console.init(gpa);
    errdefer app.console.deinit();
    log.info(.app, "{s} starting", .{config.window.title});
    try app.folders.init(gpa, io, config.user_data);
    errdefer app.folders.deinit();
    app.saved_config = user_config.read(&app.folders.vfs, config.user_data.name, gpa);
    errdefer app.freeSavedConfig();
    try app.openWindow();
    errdefer app.closeWindow();
    try app.initConsole();
    errdefer app.deinitConsole();
    try app.fonts.init(gpa, io);
    errdefer app.fonts.deinit(&app.gfx);
    try app.layout.init(gpa, &app.fonts.shaper, app.fonts.bundled);
    app.layout.clipboard = app.clipboard();
    app.console.clipboard = app.clipboard();
    const probe = app.profile.probe();
    app.gfx.setProfile(probe);
    app.layout.probe = probe;
    app.fonts.shaper.probe = probe;
}

/// Closes the window and frees everything, once nothing of the game's uses it.
pub fn deinit(app: *App) void {
    app.events.deinit(app.gpa);
    app.layout.deinit();
    app.fonts.deinit(&app.gfx);
    app.deinitConsole();
    app.closeWindow();
    app.freeSavedConfig();
    app.folders.deinit();
    app.console.deinit();
}

/// Registers the cvars `init` does, for checking a game's whole set without a window.
pub fn registerCvars(cvars: *core.CvarRegistry, defaults: video_cvars.Defaults) core.CvarRegistry.Error!void {
    try ui.Console.registerCvars(cvars);
    try video_cvars.register(cvars, defaults);
}

/// Runs the default config, the saved settings, and `autoexec_path`, and
/// starts compiling what the standard frame draws with. Call once the game's
/// cvars and commands exist; binds made before it count as defaults too.
pub fn start(app: *App) StartError!void {
    try app.commands.verifyNoShadows();
    const out = app.console.writer();
    if (app.config.default_config) |path| app.execute(path);
    try app.bindings.markDefaults();
    if (app.saved_config) |text| user_config.apply(text, &app.commands, out);
    app.freeSavedConfig();
    if (app.folders.vfs.exists("/" ++ autoexec_path)) app.execute(autoexec_path);
    if (app.config.warm_up_standard) try app.warmUpStandard();
    app.logStartup();
}

/// Compiles what `frame` draws with in the background, unless the player
/// turned `render_warm_up` off; see `Renderer.warmUp`. Call after `start`.
/// `gfx.warmUpProgress` is for a loading screen, which may be left any time.
pub fn warmUp(app: *App, frame: *const renderer.Frame) WarmUpError!void {
    if (app.cvars.boolean("render_warm_up")) try app.gfx.warmUp(frame);
}

/// Runs the console lines of `path` in the game tree.
pub fn execute(app: *App, path: []const u8) void {
    var line_buffer: [core.vfs_path.max_path_len + "exec \"\"".len]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buffer, "exec \"{s}\"", .{path}) catch return log.warn(.app, "too long a path to run: {s}", .{path});
    app.commands.execute(line, app.console.writer());
}

/// Starts a frame with `events` filled and `draw_list` empty. Null when the
/// game should end, with the settings saved.
pub fn beginFrame(app: *App) std.mem.Allocator.Error!?Frame {
    if (app.window.close_requested or app.quit) {
        log.info(.app, "shutting down", .{});
        app.saveSettings();
        app.window.stopCatchingInterrupts();
        return null;
    }
    const probe = app.profile.probe();
    const input_started = probe.start();
    app.events.clearRetainingCapacity();
    try app.window.pollEvents(&app.events, app.gpa);
    probe.stop(.input, input_started);
    if (app.clock == null) app.clock = .init();
    const elapsed_ns = app.clock.?.lap();
    app.frame = .{ .elapsed_ns = elapsed_ns, .dt = @as(f32, @floatFromInt(elapsed_ns)) / std.time.ns_per_s };
    app.draw_list.reset(app.config.clear_color);
    app.draw_list.time_seconds += app.frame.dt;
    app.passes.reset(app.config.clear_color);
    return app.frame;
}

/// Shows `event` to the UI's pointer and the console; true when the console
/// took it and the game should not see it.
pub fn takeEvent(app: *App, event: platform.InputEvent) std.mem.Allocator.Error!bool {
    app.ui_input.handle(event);
    return console_keys.route(&app.console, &app.commands, event);
}

/// Runs what `event`'s key is bound to.
pub fn runBinds(app: *App, event: platform.InputEvent) void {
    app.bindings.handle(event, &app.commands, app.console.writer());
}

/// Applies the settings and starts the UI. Declare elements in `layout` from
/// here until `endFrame`.
pub fn beginUi(app: *App) std.mem.Allocator.Error!void {
    app.syncInput();
    video_cvars.apply(&app.cvars, &app.window, &app.gfx, app.content_size);
    app.fonts.update(&app.layout);
    const probe = app.profile.probe();
    const update_started = probe.start();
    try app.console.update(app.frame.dt);
    probe.stop(.update, update_started);
    const declare_started = probe.start();
    app.fonts.glyphs.beginFrame();
    app.fonts.shaper.beginFrame();
    app.layout.begin(app.gfx.contentSize(), app.ui_input.frame(&app.window, &app.gfx, app.frame.dt));
    probe.stop(.ui_declare, declare_started);
}

/// Puts the UI and the console over `draw_list` and shows it. Showing waits
/// for the display, which paces the loop; while there is nothing to show on,
/// as when minimised, it sleeps `idle_ns` instead.
pub fn endFrame(app: *App, idle_ns: u64) EndFrameError!void {
    const probe = app.profile.probe();
    const declare_started = probe.start();
    app.console.declare(&app.layout, app.fonts.bundled);
    probe.stop(.ui_declare, declare_started);
    try app.layout.end(&app.draw_list, &app.gfx, &app.fonts.glyphs);
    app.console.selectWithPointer(&app.layout);
    app.ui_input.clear();
    const drawn = if (app.passes.isEmpty()) try app.gfx.draw(&app.draw_list) else try app.gfx.drawFrame(&app.passes);
    if (!drawn) platform.Clock.sleep(idle_ns);
    app.profile.finishFrame(app.frame.elapsed_ns);
}

/// Saves the settings to the user data folder; a failure is logged and the old
/// file kept. `beginFrame` does so as the game ends.
pub fn saveSettings(app: *App) void {
    user_config.save(&app.folders.vfs, app.config.user_data.name, &app.cvars, &app.bindings) catch |err| {
        log.warn(.app, "saving settings failed: {t}", .{err});
        return;
    };
    log.debug(.app, "settings saved", .{});
}

fn warmUpStandard(app: *App) WarmUpError!void {
    var list: renderer.DrawList = .init(app.gpa);
    defer list.deinit();
    list.camera = .{ .view = .identity, .fov_y = 1 };
    var frame: renderer.Frame = .init(app.gpa);
    defer frame.deinit();
    frame.reset(app.config.clear_color);
    video_cvars.applyLook(&app.cvars, &app.gfx);
    renderer.passes.standard(&frame, &app.gfx, &list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPass => unreachable, // its targets are its own
    };
    try app.warmUp(&frame);
}

/// The system's clipboard, for the UI.
fn clipboard(app: *App) ui.Clipboard {
    return .{ .ctx = app, .readFn = readClipboard, .writeFn = writeClipboard };
}

fn readClipboard(_: ?*anyopaque, buffer: []u8) []const u8 {
    return platform.clipboard.read(buffer);
}

fn writeClipboard(ctx: ?*anyopaque, utf8: []const u8) bool {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    return platform.clipboard.write(app.gpa, utf8);
}

fn openWindow(app: *App) InitError!void {
    app.window = try .init(video_cvars.savedWindow(app.gpa, app.config.window, app.saved_config));
    errdefer app.window.deinit();
    app.window_created = .now(app.io, .awake);
    app.vulkan_library = try .init();
    errdefer app.vulkan_library.deinit();
    app.gfx = try .createOn(app.gpa, .{ .io = app.io, .dir = app.folders.user }, &app.vulkan_library, &app.window, app.config.vulkan_host);
    errdefer app.gfx.destroy();
    app.draw_list = .init(app.gpa);
    errdefer app.draw_list.deinit();
    app.passes = .init(app.gpa);
    errdefer app.passes.deinit();
    app.draw_list.reset(app.config.clear_color);
    _ = try app.gfx.draw(&app.draw_list);
    app.first_frame = .now(app.io, .awake);
}

fn closeWindow(app: *App) void {
    app.passes.deinit();
    app.draw_list.deinit();
    app.gfx.destroy();
    app.vulkan_library.deinit();
    app.window.deinit();
}

/// The cvars, commands, and binds, and what the console needs to run them.
fn initConsole(app: *App) InitError!void {
    app.cvars = .init(app.gpa);
    errdefer app.cvars.deinit();
    try registerCvars(&app.cvars, .{ .window = app.config.window, .scaling = app.config.scaling });
    app.commands = .init(app.gpa, &app.cvars);
    errdefer app.commands.deinit();
    app.bindings = .init(app.gpa);
    errdefer app.bindings.deinit();
    try app.commands.registerBuiltins();
    try app.bindings.registerCommands(&app.commands);
    try app.console.registerCommands(&app.commands);
    app.console_exec = .{ .vfs = &app.folders.vfs };
    app.commands.setExecSource(app.console_exec.source());
    app.stdout = std.Io.File.stdout().writer(app.io, &app.stdout_buffer);
    app.console.mirror = &app.stdout.interface;
}

fn deinitConsole(app: *App) void {
    app.bindings.deinit();
    app.commands.deinit();
    app.cvars.deinit();
}

fn freeSavedConfig(app: *App) void {
    if (app.saved_config) |text| app.gpa.free(text);
    app.saved_config = null;
}

/// Mouse capture and typed text, as the game and the console want them now.
fn syncInput(app: *App) void {
    const captured = app.capture_mouse and !app.console.is_open;
    if (captured != app.window.relative_mouse) app.window.setRelativeMouse(captured);
    const text = app.text_input or app.console.is_open;
    if (text != app.text_input_active) app.window.setTextInput(text);
    app.text_input_active = text;
}

/// How long startup took, so regressions are visible in every run: until the
/// window existed, until its first frame was presented (when it becomes
/// visible), and until the loop could start.
fn logStartup(app: *const App) void {
    log.info(.app, "startup: window created in {d:.1} ms, first frame in {d:.1} ms, ready in {d:.1} ms", .{
        msBetween(app.started, app.window_created),
        msBetween(app.started, app.first_frame),
        msBetween(app.started, .now(app.io, .awake)),
    });
}

fn msBetween(from: std.Io.Timestamp, to: std.Io.Timestamp) f64 {
    const ns: f64 = @floatFromInt(from.durationTo(to).nanoseconds);
    return ns / std.time.ns_per_ms;
}
