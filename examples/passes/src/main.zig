//! A 3D scene whose frame the game puts together itself: fog from depth, a
//! half-size glow, an outline around chosen objects, a lens over a snapshot,
//! a second view, and UI that none of it touches. Keys 1 to 6 switch each.

const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const App = @import("app").App;
const Effects = @import("Effects.zig");
const Scene = @import("Scene.zig");

const switch_names = std.meta.fieldNames(Effects.Switches);

pub fn main(init: std.process.Init) !void {
    var app: App = undefined;
    try app.init(init.gpa, init.io, .{
        .user_data = .{ .organisation = "ousia_examples", .name = "passes" },
        .window = .{ .title = "Passes example" },
        .warm_up_standard = false,
    });
    defer app.deinit();
    var scene: Scene = try .init(init.gpa, &app.gfx);
    defer scene.deinit();
    var effects: Effects = try .init(&app.gfx);
    defer effects.deinit();

    var keys: Keys = .{ .switches = &effects.switches };
    try keys.register(&app);
    try app.start();
    if (!try warmUp(&app, &effects, &scene)) return;

    var seconds: f32 = 0;
    while (try app.beginFrame()) |frame| {
        for (app.events.items) |event| if (!try app.takeEvent(event)) app.runBinds(event);
        seconds += frame.dt;
        try scene.draw(&app.draw_list, seconds);
        try effects.add(&app.passes, &app.draw_list, &scene, seconds);
        try app.beginUi();
        ui.widgets.box(ui.widgets.panel(&app.layout.theme, .{}))({
            inline for (switch_names, 1..) |name, key| {
                const style: ui.widgets.TextStyle = if (@field(effects.switches, name)) .body else .dim;
                ui.widgets.label(&app.layout, std.fmt.comptimePrint("{d} {s}", .{ key, name }), style);
            }
        });
        try app.endFrame(0);
    }
}

/// Compiles what the game's frames draw with, behind a loading screen a key
/// skips. False when the game should end.
fn warmUp(app: *App, effects: *const Effects, scene: *const Scene) !bool {
    try effects.add(&app.passes, &app.draw_list, scene, 0);
    try app.warmUp(&app.passes);
    while (!app.gfx.warmUpProgress().isDone()) {
        _ = try app.beginFrame() orelse return false;
        for (app.events.items) |event| {
            if (!try app.takeEvent(event) and event.kind == .key and event.kind.key.down) return true;
        }
        try app.beginUi();
        const progress = app.gfx.warmUpProgress();
        ui.widgets.box(ui.widgets.panel(&app.layout.theme, .{}))({
            ui.widgets.label(&app.layout, app.layout.print("Preparing shaders {d} / {d}, press a key to skip", .{ progress.done, progress.total }), .body);
        });
        try app.endFrame(0);
    }
    return true;
}

/// A command per switch, bound to the number keys.
const Keys = struct {
    switches: *Effects.Switches,

    fn register(keys: *Keys, app: *App) !void {
        inline for (switch_names, .{ .@"1", .@"2", .@"3", .@"4", .@"5", .@"6" }) |name, key| {
            try app.commands.register(.{ .name = "toggle_" ++ name, .handler = Toggle(name).run, .ctx = keys });
            try app.bindings.set(key, "toggle_" ++ name);
        }
    }

    fn Toggle(comptime name: []const u8) type {
        return struct {
            fn run(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
                const keys: *Keys = @ptrCast(@alignCast(ctx.?));
                const value = &@field(keys.switches, name);
                value.* = !value.*;
            }
        };
    }
};
