//! Glass and smoke drawn far to near: two tinted panes with smoke and
//! sparks between them, in front of a solid box, and glass that needs its
//! layers peeled. `--peel-layers N` peels at most N of them (0 for none),
//! `--spectrum-samples N` follows dispersive glass at N wavelengths, and
//! `--at SECONDS` stops the clock there, for comparing pictures.

const std = @import("std");
const App = @import("app").App;
const Scene = @import("Scene.zig");

pub fn main(init: std.process.Init) !void {
    var app: App = undefined;
    try app.init(init.gpa, init.io, .{
        .user_data = .{ .organisation = "ousia_examples", .name = "glass" },
        .window = .{ .title = "Glass example" },
    });
    defer app.deinit();
    var scene: Scene = try .init(&app.gfx);
    defer scene.deinit();
    if (try option(init.minimal.args, "--peel-layers")) |max| app.gfx.setTransparentLayersMax(@intFromFloat(max));
    if (try option(init.minimal.args, "--spectrum-samples")) |count| app.gfx.setGlassSpectrumSamples(@intFromFloat(count));
    const stopped_at = try option(init.minimal.args, "--at");
    try app.start();

    const looks: Scene.Looks = .{};
    while (try app.beginFrame()) |_| {
        for (app.events.items) |event| if (!try app.takeEvent(event)) app.runBinds(event);
        const seconds = stopped_at orelse @as(f32, @floatCast(app.draw_list.time_seconds));
        try scene.draw(&app.draw_list, &looks, seconds);
        try app.beginUi();
        try app.endFrame(0);
    }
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
