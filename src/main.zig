const std = @import("std");
const Io = std.Io;

const ousia = @import("root.zig");

pub fn main(init: std.process.Init) !void {
    ousia.init(init.io);
}
