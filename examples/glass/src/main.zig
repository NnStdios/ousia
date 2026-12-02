//! Glass and smoke drawn far to near: two tinted panes with smoke and
//! sparks between them, in front of a solid box.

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
    try app.start();

    const looks: Scene.Looks = .{};
    while (try app.beginFrame()) |_| {
        for (app.events.items) |event| if (!try app.takeEvent(event)) app.runBinds(event);
        try scene.draw(&app.draw_list, &looks, @floatCast(app.draw_list.time_seconds));
        try app.beginUi();
        try app.endFrame(0);
    }
}
