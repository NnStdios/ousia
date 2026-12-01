//! Converts a lossless sound to Opus.

const std = @import("std");
const opus_encode = @import("opus_encode.zig");
const program = @import("program.zig");
const sound_import = @import("sound_import.zig");

const usage =
    \\usage: assetc_sound <input.flac|input.wav> <output.opus> [--bitrate <kbit/s>]
    \\
    \\  --bitrate <n>     target bitrate, 6 to 510 (default 96)
    \\
;

pub fn main(init: std.process.Init) !u8 {
    return program.run(init, usage, convert);
}

fn convert(arena: std.mem.Allocator, io: std.Io, args: []const [:0]const u8, diagnostics: *std.Io.Writer) !void {
    const options = parseOptions(args[2..]) orelse return error.BadArguments;
    const bytes = try sound_import.importFile(arena, io, args[0], options, diagnostics);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = bytes });
}

/// The flags after the paths, or null when they do not parse.
fn parseOptions(flags: []const [:0]const u8) ?sound_import.Options {
    if (flags.len == 0) return .{};
    if (flags.len != 2 or !std.mem.eql(u8, flags[0], "--bitrate")) return null;
    const bitrate_kbps = std.fmt.parseInt(u32, flags[1], 10) catch return null;
    if (bitrate_kbps < opus_encode.bitrate_kbps_min or bitrate_kbps > opus_encode.bitrate_kbps_max) return null;
    return .{ .bitrate_kbps = bitrate_kbps };
}

test {
    _ = &opus_encode;
    _ = &sound_import;
}
