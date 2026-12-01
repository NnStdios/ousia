//! Converts an image to the packed texture the game loads.

const std = @import("std");
const program = @import("program.zig");
const texture_import = @import("texture_import.zig");

const usage =
    \\usage: assetc_texture <input.png|input.jpg> <output.ktx2> [--linear] [--quality <1-100>]
    \\
    \\  --linear          a data image (mask, normal map): no sRGB, no alpha weighting
    \\  --quality <n>     below 100, trade quality for a smaller file (default 100: lossless over BC7)
    \\
;

pub fn main(init: std.process.Init) !u8 {
    return program.run(init, usage, convert);
}

fn convert(arena: std.mem.Allocator, io: std.Io, args: []const [:0]const u8, diagnostics: *std.Io.Writer) !void {
    const options = parseOptions(args[2..]) orelse return error.BadArguments;
    const bytes = try texture_import.importFile(arena, args[0], options, diagnostics);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = bytes });
}

/// The flags after the paths, or null when they do not parse.
fn parseOptions(flags: []const [:0]const u8) ?texture_import.Options {
    var options: texture_import.Options = .{};
    var i: usize = 0;
    while (i < flags.len) : (i += 1) {
        if (std.mem.eql(u8, flags[i], "--linear")) {
            options.color_space = .linear;
        } else if (std.mem.eql(u8, flags[i], "--quality") and i + 1 < flags.len) {
            i += 1;
            options.quality = std.fmt.parseInt(u7, flags[i], 10) catch return null;
            if (options.quality < 1 or options.quality > 100) return null;
        } else return null;
    }
    return options;
}

test {
    _ = &texture_import;
    _ = @import("mipmaps.zig");
}
