//! A window with a few quads and a texture, on the engine's layers alone.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const renderer = @import("renderer");

const background: renderer.DrawList.Color = .{ 0.02, 0.02, 0.03, 1 };
const tiles_path = "/assets/tiles.ktx2";

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    core.log.init(io);

    var window = try platform.Window.init(.{ .title = "Window example" });
    defer window.deinit();
    var vulkan_library = try platform.VulkanLibrary.init();
    defer vulkan_library.deinit();
    // A game passes its user data folder as `dir` to keep the pipeline cache between launches.
    var gfx = try renderer.Renderer.create(gpa, .{ .io = io, .dir = null }, &vulkan_library, &window);
    defer gfx.destroy();

    const tiles = try loadTexture(gpa, io, &gfx);
    defer gfx.destroyTexture(tiles);

    var list = renderer.DrawList.init(gpa);
    defer list.deinit();
    var events: std.ArrayList(platform.InputEvent) = .empty;
    defer events.deinit(gpa);
    while (!window.close_requested) {
        events.clearRetainingCapacity();
        try window.pollEvents(&events, gpa);
        list.reset(background);
        try list.quad(.{ .x = 80, .y = 80, .width = 240, .height = 240 }, .{ 0.8, 0.1, 0.1, 1 });
        try list.roundedQuad(.{ .x = 400, .y = 80, .width = 240, .height = 240 }, .{ 0.1, 0.5, 0.8, 1 }, .all(48));
        try list.texturedQuad(.{ .x = 720, .y = 80, .width = 240, .height = 240 }, tiles, .full_uv, .{ 1, 1, 1, 1 });
        const drawn = try gfx.draw(&list);
        if (!drawn) platform.Clock.sleep(10 * std.time.ns_per_ms); // minimised
    }
}

fn loadTexture(gpa: std.mem.Allocator, io: std.Io, gfx: *renderer.Renderer) !renderer.Texture {
    var data = core.built_data.open(gpa, io) orelse return error.NoBuiltData;
    defer data.close(io);
    var source = core.built_data.source(io, data);
    var vfs = core.Vfs.init(gpa);
    defer vfs.deinit();
    try vfs.mount("/", source.source());
    const bytes = vfs.read(tiles_path, gpa) orelse return error.TextureNotFound;
    defer gpa.free(bytes);
    var image = try renderer.ktx2.decode(gpa, bytes);
    defer image.deinit(gpa);
    return gfx.createTexture(image.desc(tiles_path));
}
