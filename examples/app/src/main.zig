//! A square moved with the arrow keys, on the application layer: rebindable
//! keys, saved settings, a console (`), a fixed tick rate, and sound.

const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const App = @import("app").App;
const TickAccumulator = @import("app").TickAccumulator;
const AppAudio = @import("app_audio").AppAudio;

const tick_rate_hz = 60;
const catch_up_ns_max = std.time.ns_per_s / 10;
const square_size = 80;
const start_position: [2]f32 = .{ 200, 200 };
const blip_path = "/assets/blip";

const Square = struct {
    sound: *AppAudio,
    position: [2]f32 = start_position,
    held: std.EnumArray(Direction, bool) = .initFill(false),

    const Direction = enum { left, right, up, down };

    fn tick(square: *Square, speed: f32) void {
        const step = speed / tick_rate_hz;
        for ([_]Direction{ .left, .up }, [_]Direction{ .right, .down }, &square.position) |back, forward, *axis| {
            if (square.held.get(back)) axis.* -= step;
            if (square.held.get(forward)) axis.* += step;
        }
    }

    fn registerCommands(square: *Square, commands: *core.CommandRegistry) !void {
        inline for (comptime std.enums.values(Direction)) |direction| {
            const name = "move_" ++ @tagName(direction);
            try commands.register(.{ .name = "+" ++ name, .handler = Hold(direction, true).run, .ctx = square });
            try commands.register(.{ .name = "-" ++ name, .handler = Hold(direction, false).run, .ctx = square });
        }
        try commands.register(.{ .name = "go_home", .description = "go back to the start", .handler = goHome, .ctx = square });
    }

    fn Hold(direction: Direction, held: bool) type {
        return struct {
            fn run(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
                const square: *Square = @ptrCast(@alignCast(ctx.?));
                square.held.set(direction, held);
            }
        };
    }

    fn goHome(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
        const square: *Square = @ptrCast(@alignCast(ctx.?));
        square.position = start_position;
        _ = square.sound.audio.play(blip_path, .{});
    }
};

pub fn main(init: std.process.Init) !void {
    var app: App = undefined;
    try app.init(init.gpa, init.io, .{
        .user_data = .{ .organisation = "ousia_examples", .name = "app" },
        .window = .{ .title = "App example" },
        .clear_color = .{ 0.02, 0.02, 0.03, 1 },
    });
    defer app.deinit();
    var sound: AppAudio = undefined;
    try sound.init(&app, .{});
    defer sound.deinit();

    var square: Square = .{ .sound = &sound };
    try square.registerCommands(&app.commands);
    _ = try app.cvars.register(.{ .name = "move_speed", .description = "Pixels per second", .default = .{ .floating = 400 }, .min = 0, .max = 4000 });
    try app.bindings.set(.leftarrow, "+move_left");
    try app.bindings.set(.rightarrow, "+move_right");
    try app.bindings.set(.uparrow, "+move_up");
    try app.bindings.set(.downarrow, "+move_down");
    try app.bindings.set(.space, "go_home");
    try app.start();
    sound.start();

    var accumulator: TickAccumulator = .init(tick_rate_hz, catch_up_ns_max);
    while (try app.beginFrame()) |frame| {
        for (app.events.items) |event| if (!try app.takeEvent(event)) app.runBinds(event);
        for (0..accumulator.advance(frame.elapsed_ns).ticks) |_| square.tick(@floatCast(app.cvars.get("move_speed").?.value.floating));
        try app.draw_list.quad(.{ .x = square.position[0], .y = square.position[1], .width = square_size, .height = square_size }, .{ 0.8, 0.1, 0.1, 1 });
        try app.beginUi();
        ui.widgets.label(&app.layout, "Arrows move, space goes home, ` opens the console", .body);
        try app.endFrame(accumulator.nsUntilNextTick());
    }
}
