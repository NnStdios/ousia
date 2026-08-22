const std = @import("std");
const Io = std.Io;

pub fn init(io: std.Io) void {
    gameLoop(io);
}

fn gameLoop(io: std.Io) void {
    const clock: Io.Clock = .awake;
    const fixed_dt: u64 = 1000000000 / 60;
    var accumulator: u64 = 0;
    var start_time = clock.now(io);
    var end_time = start_time;

    while (!shouldQuit()) {
        inputUpdate();

        if (accumulator > 0.25 * 1000000000) accumulator = 0.25 * 1000000000;
        while (accumulator > fixed_dt) {
            fixedUpdate();
            accumulator -= fixed_dt;
        }

        update();

        renderUpdate();

        end_time = clock.now(io);
        accumulator += @intCast(start_time.durationTo(end_time).toNanoseconds());
        start_time = end_time;
    }
}

fn inputUpdate() void {
    std.debug.print("Input Update", .{});
}

fn update() void {
    std.debug.print("Update", .{});
}

fn fixedUpdate() void {
    std.debug.print("Fixed Update", .{});
}

fn renderUpdate() void {
    std.debug.print("Render Update", .{});
}

fn shouldQuit() bool {
    return false;
}
