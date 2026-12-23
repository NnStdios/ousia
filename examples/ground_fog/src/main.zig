//! Fog over the floor of a yard, which a ball rolling in a circle stirs, with
//! a wall, crates, a post, and a fence standing in it. `--among` has what
//! blends slide through it, there and back: a pane of red glass, a blended
//! pane, a smoke sprite, a glow, and a puff of particles; `--among-at METRES`
//! holds them that far behind its middle. `--at SECONDS` stops
//! there after running up to it, for comparing pictures. `--turn DEGREES` and
//! `--down DEGREES` turn the camera, `--turning` keeps it turning, and `--eye
//! HEIGHT` puts it that high. `--no-fog` hides the fog, `--even` has nothing
//! stir it, and `--size METRES` makes it that wide. `--sky` lights the yard by
//! a sky with a sun casting shadows. `--steps N` and `--full` set how finely
//! the fog is drawn, each through its cvar. `--profile` logs the frame, the slowest
//! one, and each GPU pass's time twice a second, without vsync.

const std = @import("std");
const core = @import("core");
const App = @import("app").App;
const Scene = @import("Scene.zig");

pub fn main(init: std.process.Init) !void {
    var app: App = undefined;
    try app.init(init.gpa, init.io, .{
        .user_data = .{ .organisation = "ousia_examples", .name = "ground_fog" },
        .window = .{ .title = "Ground fog example" },
    });
    defer app.deinit();
    const args = init.minimal.args;
    var scene: Scene = try .init(init.gpa, &app.gfx, try option(args, "--size") orelse 16);
    defer scene.deinit();
    const stopped_at = try option(args, "--at");
    var view: Scene.View = .{
        .turn_degrees = try option(args, "--turn") orelse 0,
        .down_degrees = try option(args, "--down") orelse 7,
        .eye_height = try option(args, "--eye") orelse 1.65,
        .fog = !flag(args, "--no-fog"),
        .among = if (flag(args, "--among")) .sliding else if (try option(args, "--among-at")) |place| .{ .held = place } else .none,
    };
    const turning = flag(args, "--turning");
    const stirs = !flag(args, "--even");
    try app.start();
    if (flag(args, "--sky")) app.gfx.setSky(Scene.sky);
    if (try option(args, "--steps")) |count| try app.cvars.set("render_ground_fog_steps", .{ .integer = @intFromFloat(count) });
    if (flag(args, "--full")) try app.cvars.set("render_ground_fog_half_resolution", .{ .boolean = false });

    const profiled = flag(args, "--profile");
    app.profile.setEnabled(profiled);
    if (profiled) try app.cvars.set("render_vsync", .{ .boolean = false });
    var windows_logged: u64 = 0;
    var slowest: f32 = 0;

    var seconds: f32 = 0;
    const start: f64 = if (stopped_at == null) 0 else settling_seconds;
    while (try app.beginFrame()) |frame| {
        for (app.events.items) |event| if (!try app.takeEvent(event)) app.runBinds(event);
        // Stopped, even frames step the fog evenly, so that two runs end alike.
        const step = if (app.draw_list.time_seconds < start) 0 else if (stopped_at) |at| @min(1.0 / 60.0, @max(at - seconds, 0)) else frame.dt;
        seconds += step;
        slowest = @max(slowest, frame.dt);
        if (turning) view.turn_degrees = 20 * @sin(seconds);
        app.gfx.stepGroundFog(step, if (stirs) &.{Scene.ballAt(seconds)} else &.{});
        try scene.draw(&app.draw_list, seconds, view);
        try app.beginUi();
        try app.endFrame(0);
        if (app.profile.windows_finished != windows_logged) {
            windows_logged = app.profile.windows_finished;
            logProfile(&app.profile, slowest * 1000);
            slowest = 0;
        }
    }
}

/// How long the fog may take to be compiled before a run that stops begins.
const settling_seconds = 3;

fn logProfile(profile: *const core.FrameProfile, slowest_ms: f32) void {
    var line_buffer: [2048]u8 = undefined;
    var line: std.Io.Writer = .fixed(&line_buffer);
    for (profile.gpuPasses()) |pass| {
        const separator = if (pass.part.len == 0) "" else "_";
        line.print(" {s}{s}{s}={d:.3}", .{ pass.label, separator, pass.part, pass.ms }) catch break;
    }
    core.log.info(.app, "frame profile, ms: frame={d:.3} slowest={d:.3}{s}", .{ profile.frame_ms, slowest_ms, line.buffered() });
}

/// Whether `name` was given.
fn flag(args: std.process.Args, name: []const u8) bool {
    var it = args.iterate();
    while (it.next()) |arg| if (std.mem.eql(u8, arg, name)) return true;
    return false;
}

/// The number after `name`, if it was given.
fn option(args: std.process.Args, name: []const u8) !?f32 {
    var it = args.iterate();
    while (it.next()) |arg| {
        if (!std.mem.eql(u8, arg, name)) continue;
        return try std.fmt.parseFloat(f32, it.next() orelse return error.MissingOptionValue);
    }
    return null;
}
