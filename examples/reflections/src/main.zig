//! Shiny surfaces mirroring what moves, by tracing rays: a polished block in
//! the viewer's hands shows a red figure standing behind them. `--mirror`
//! polishes the wall ahead instead, which then fills the view. `--wall` puts
//! a wall in front of the figure, `--glass` a red pane there, `--moving-glass`
//! a green one that moves, `--lamp` lights the figure's front, `--rough X` makes what is polished rougher,
//! `--figures N` draws more figures, `--hidden` puts them where nothing
//! mirrors them, `--skinned` moves their arms by joints, and `--no-rays` leaves the reflection probe alone. `--at
//! SECONDS` stops the clock there, for comparing pictures, and `--profile`
//! logs the frame and each GPU pass's time twice a second, without vsync.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const App = @import("app").App;
const Scene = @import("Scene.zig");

/// Pixels along each side of the reflection probe's cubemap.
const probe_size = 256;

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args;
    var app: App = undefined;
    try app.init(init.gpa, init.io, .{
        .user_data = .{ .organisation = "ousia_examples", .name = "reflections" },
        .window = .{ .title = "Reflections example" },
    });
    defer app.deinit();
    var scene: Scene = try .init(&app.gfx, .{
        .wall = flag(args, "--wall"),
        .glass = flag(args, "--glass"),
        .moving_glass = flag(args, "--moving-glass"),
        .lamp = flag(args, "--lamp"),
        .mirror = flag(args, "--mirror"),
        .hidden = flag(args, "--hidden"),
        .skinned = flag(args, "--skinned"),
        .roughness = try option(args, "--rough") orelse 0.05,
        .figures = @intFromFloat(try option(args, "--figures") orelse 1),
    });
    defer scene.deinit();
    var probes: renderer.ReflectionProbes = try .init(init.gpa, &app.gfx, probe_size);
    defer probes.deinit(&app.gfx);
    try probes.set(&app.gfx, &.{Scene.probe()});
    const stopped_at = try option(args, "--at");
    try app.start();
    try app.cvars.set("render_ray_traced_reflections", .{ .boolean = !flag(args, "--no-rays") });

    const profiled = flag(args, "--profile");
    app.profile.setEnabled(profiled);
    if (profiled) try app.cvars.set("render_vsync", .{ .boolean = false });
    var windows_logged: u64 = 0;

    while (try app.beginFrame()) |_| {
        for (app.events.items) |event| if (!try app.takeEvent(event)) app.runBinds(event);
        const seconds = stopped_at orelse @as(f32, @floatCast(app.draw_list.time_seconds));
        try scene.draw(&app.draw_list, seconds);
        try app.beginUi();
        if (probes.isCapturing()) {
            try probes.captureNext(&app.passes, &app.gfx, &app.draw_list);
            app.draw_list.reflection_probes = probes.drawn();
            try renderer.passes.standard(&app.passes, &app.gfx, &app.draw_list);
        }
        app.draw_list.reflection_probes = probes.drawn();
        try app.endFrame(0);
        if (app.profile.windows_finished != windows_logged) {
            windows_logged = app.profile.windows_finished;
            logProfile(&app.profile);
        }
    }
}

fn logProfile(profile: *const core.FrameProfile) void {
    var line_buffer: [2048]u8 = undefined;
    var line: std.Io.Writer = .fixed(&line_buffer);
    for (profile.gpuPasses()) |pass| {
        const separator = if (pass.part.len == 0) "" else "_";
        line.print(" {s}{s}{s}={d:.3}", .{ pass.label, separator, pass.part, pass.ms }) catch break;
    }
    core.log.info(.app, "frame profile, ms: frame={d:.3}{s}", .{ profile.frame_ms, line.buffered() });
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
