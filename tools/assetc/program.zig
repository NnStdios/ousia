//! What every converter's `main` does around its conversion.

const std = @import("std");

/// Runs `convert(arena, io, args, diagnostics)` on the arguments after the
/// program's name, and returns the exit code. `convert` returns
/// `error.BadArguments` for arguments it does not take, which prints `usage`.
pub fn run(init: std.process.Init, usage: []const u8, convert: anytype) !u8 {
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];
    if (args.len < 2) return printUsage(usage);
    var diagnostics: std.Io.Writer.Allocating = .init(arena);
    const result: anyerror!void = convert(arena, init.io, args, &diagnostics.writer);
    if (diagnostics.written().len != 0) std.debug.print("{s}", .{diagnostics.written()});
    result catch |err| {
        if (err == error.BadArguments) return printUsage(usage);
        std.debug.print("{s}: import failed: {t}\n", .{ args[0], err });
        return 1;
    };
    return 0;
}

fn printUsage(usage: []const u8) u8 {
    std.debug.print("{s}", .{usage});
    return 2;
}
