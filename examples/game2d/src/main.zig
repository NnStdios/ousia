//! A small 2D game to copy and start from: `Game.zig` has the rules,
//! `Scene.zig` the looks, and this the window, keys, sound, and text.

const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const App = @import("app").App;
const TickAccumulator = @import("app").TickAccumulator;
const AppAudio = @import("app_audio").AppAudio;
const Game = @import("Game.zig");
const Scene = @import("Scene.zig");

const catch_up_ns_max = std.time.ns_per_s / 10;

/// What the player's keys change.
const Controls = struct {
    held: Game.Input = .{},
    restart: bool = false,

    fn register(controls: *Controls, app: *App) !void {
        inline for (comptime std.meta.fieldNames(Game.Input)) |direction| {
            const name = "move_" ++ direction;
            try app.commands.register(.{ .name = "+" ++ name, .handler = Hold(direction, true).run, .ctx = controls });
            try app.commands.register(.{ .name = "-" ++ name, .handler = Hold(direction, false).run, .ctx = controls });
        }
        try app.commands.register(.{ .name = "restart", .description = "start the garden over", .handler = restartCommand, .ctx = controls });
        try app.bindings.set(.a, "+move_left");
        try app.bindings.set(.d, "+move_right");
        try app.bindings.set(.w, "+move_up");
        try app.bindings.set(.s, "+move_down");
        try app.bindings.set(.r, "restart");
    }

    fn Hold(comptime direction: []const u8, is_held: bool) type {
        return struct {
            fn run(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
                const controls: *Controls = @ptrCast(@alignCast(ctx.?));
                @field(controls.held, direction) = is_held;
            }
        };
    }

    fn restartCommand(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
        const controls: *Controls = @ptrCast(@alignCast(ctx.?));
        controls.restart = true;
    }
};

pub fn main(init: std.process.Init) !void {
    var app: App = undefined;
    try app.init(init.gpa, init.io, .{
        .user_data = .{ .organisation = "ousia_examples", .name = "game2d" },
        .window = .{ .title = "Moth garden" },
        .clear_color = .{ 0.001, 0.006, 0.008, 1 },
    });
    defer app.deinit();
    var sound: AppAudio = undefined;
    try sound.init(&app, .{});
    defer sound.deinit();
    var controls: Controls = .{};
    try controls.register(&app);

    var game: Game = try .init(init.gpa, @embedFile("garden.txt"));
    defer game.deinit(init.gpa);
    var scene: Scene = try .init(init.gpa, &app.folders.vfs, &app.gfx, game.moth.position);
    defer scene.deinit();
    try app.start();
    sound.start();

    var accumulator: TickAccumulator = .init(Game.tick_rate_hz, catch_up_ns_max);
    while (try app.beginFrame()) |frame| {
        for (app.events.items) |event| if (!try app.takeEvent(event)) app.runBinds(event);
        if (controls.restart) game.restart();
        controls.restart = false;
        const step = accumulator.advance(frame.elapsed_ns);
        for (0..step.ticks) |_| playEvents(&sound, game.tick(controls.held));
        try scene.draw(&app.draw_list, &game, step.alpha, frame.dt);
        try app.beginUi();
        declareUi(&app.layout, &game);
        try app.endFrame(accumulator.nsUntilNextTick());
    }
}

fn playEvents(sound: *AppAudio, events: std.EnumSet(Game.Event)) void {
    var each = events.iterator();
    while (each.next()) |event| _ = sound.audio.play(switch (event) {
        .collected => "/assets/collect",
        .hit => "/assets/splash",
        .won => "/assets/win",
    }, .{});
}

fn declareUi(layout: *ui.Ui, game: *const Game) void {
    ui.widgets.box(.{ .width = .grow, .height = .grow, .padding = 16, .direction = .column })({
        ui.widgets.label(layout, layout.print("Embers {d} / {d}", .{ game.collectedCount(), game.ember_count }), .title);
        ui.widgets.label(layout, "WASD fly, R starts over, ` opens the console", .dim);
        if (game.isWon()) ui.widgets.box(ui.widgets.centered)({
            ui.widgets.box(ui.widgets.panel(&layout.theme, .{ .align_x = .center }))({
                ui.widgets.label(layout, "The garden is awake", .title);
                ui.widgets.label(layout, "R to fly again", .body);
            });
        });
    });
}

test {
    _ = Game;
}
