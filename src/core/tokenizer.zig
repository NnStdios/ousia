//! Console-line tokenizer: whitespace-separated arguments with quoting,
//! the escape set shared with `config_file.zig`, and `#` comments. Used
//! by the command registry for console input and `exec` files.

const std = @import("std");

/// Longest line the console layer accepts; also the size of the unescape
/// buffer callers pass to `tokenize`.
pub const max_line_len: usize = 1024;

/// Most arguments one line may carry.
pub const max_args: usize = 64;

pub const Error = error{
    LineTooLong,
    TooManyArgs,
    UnterminatedQuote,
};

/// The byte a backslash escapes `c` to, or null when `c` is not an
/// escape (a backslash before it stays literal). Shared with
/// `config_file.zig` so the two formats cannot drift apart.
pub fn unescape(c: u8) ?u8 {
    return switch (c) {
        '"' => '"',
        '\\' => '\\',
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        else => null,
    };
}

/// Splits `line` into arguments, written into `args`, and returns the
/// used slice of it. Arguments are separated by whitespace runs; double
/// quotes group whitespace and allow empty arguments (`""`); the escapes
/// of `unescape` apply only inside quotes (matching config files); `#` at
/// the start of a token comments out the rest of the line, but is literal
/// inside quotes. Token bytes are unescaped copies in `buf`, which must
/// be at least `line.len` long (unescaping never grows).
pub fn tokenize(line: []const u8, args: [][]const u8, buf: []u8) Error![]const []const u8 {
    if (line.len > max_line_len) return error.LineTooLong;
    std.debug.assert(buf.len >= line.len);

    var count: usize = 0;
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        while (i < line.len and isSpace(line[i])) i += 1;
        if (i >= line.len) break;
        if (line[i] == '#') break;

        if (count >= args.len) return error.TooManyArgs;
        const start = n;
        var quoted = false;
        while (i < line.len) {
            const c = line[i];
            if (c == '"') {
                quoted = !quoted;
                i += 1;
                continue;
            }
            if (!quoted and isSpace(c)) break;
            if (quoted and c == '\\' and i + 1 < line.len) {
                if (unescape(line[i + 1])) |e| {
                    buf[n] = e;
                    n += 1;
                    i += 2;
                    continue;
                }
            }
            buf[n] = c;
            n += 1;
            i += 1;
        }
        if (quoted) return error.UnterminatedQuote;
        args[count] = buf[start..n];
        count += 1;
    }
    return args[0..count];
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

test "tokenizer splits on whitespace runs" {
    var args: [max_args][]const u8 = undefined;
    var buf: [max_line_len]u8 = undefined;

    var got = try tokenize("sv_tick_rate  64", &args, &buf);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("sv_tick_rate", got[0]);
    try std.testing.expectEqualStrings("64", got[1]);

    got = try tokenize("\ta\t \t\tb", &args, &buf);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("a", got[0]);
    try std.testing.expectEqualStrings("b", got[1]);
}

test "tokenizer quoting groups whitespace and keeps empty arguments" {
    var args: [max_args][]const u8 = undefined;
    var buf: [max_line_len]u8 = undefined;

    const got = try tokenize("echo \"\" \"a b\" \t\"\"", &args, &buf);
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqualStrings("", got[1]);
    try std.testing.expectEqualStrings("a b", got[2]);
    try std.testing.expectEqualStrings("", got[3]);
}

test "tokenizer unescapes inside quotes and keeps backslashes outside literal" {
    var args: [max_args][]const u8 = undefined;
    var buf: [max_line_len]u8 = undefined;

    var got = try tokenize("motd \"a\\nb\\tc\\\"d\\\\e\" \\q", &args, &buf);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("a\nb\tc\"d\\e", got[1]);
    try std.testing.expectEqualStrings("\\q", got[2]);

    got = try tokenize("echo c:\\path\\x", &args, &buf);
    try std.testing.expectEqualStrings("c:\\path\\x", got[1]);
}

test "tokenizer rejects unterminated quotes" {
    var args: [max_args][]const u8 = undefined;
    var buf: [max_line_len]u8 = undefined;

    try std.testing.expectError(error.UnterminatedQuote, tokenize("echo \"abc", &args, &buf));
    try std.testing.expectError(error.UnterminatedQuote, tokenize("ec\"ho abc", &args, &buf));
}

test "tokenizer comments with # outside quotes" {
    var args: [max_args][]const u8 = undefined;
    var buf: [max_line_len]u8 = undefined;

    var got = try tokenize("echo a # b c", &args, &buf);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("a", got[1]);

    got = try tokenize("# whole line", &args, &buf);
    try std.testing.expectEqual(@as(usize, 0), got.len);

    got = try tokenize("echo \"a # b\" # c", &args, &buf);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("a # b", got[1]);
}

test "tokenizer handles CRLF and blank lines" {
    var args: [max_args][]const u8 = undefined;
    var buf: [max_line_len]u8 = undefined;

    var got = try tokenize("help\r\n", &args, &buf);
    try std.testing.expectEqual(@as(usize, 1), got.len);

    got = try tokenize("\r\n", &args, &buf);
    try std.testing.expectEqual(@as(usize, 0), got.len);

    got = try tokenize("", &args, &buf);
    try std.testing.expectEqual(@as(usize, 0), got.len);
}

test "tokenizer caps argument count" {
    var args: [max_args][]const u8 = undefined;
    var buf: [max_line_len]u8 = undefined;

    const fits = try std.testing.allocator.alloc(u8, 2 * (max_args - 1) - 1);
    defer std.testing.allocator.free(fits);
    for (fits, 0..) |*b, i| b.* = if (i % 2 == 0) 'a' else ' ';
    const ok = try tokenize(fits, &args, &buf);
    try std.testing.expectEqual(max_args - 1, ok.len);

    const exact = try std.testing.allocator.alloc(u8, 2 * max_args - 1);
    defer std.testing.allocator.free(exact);
    for (exact, 0..) |*b, i| b.* = if (i % 2 == 0) 'a' else ' ';
    const at_cap = try tokenize(exact, &args, &buf);
    try std.testing.expectEqual(max_args, at_cap.len);

    const too_many = try std.testing.allocator.alloc(u8, 2 * (max_args + 1) - 1);
    defer std.testing.allocator.free(too_many);
    for (too_many, 0..) |*b, i| b.* = if (i % 2 == 0) 'a' else ' ';
    try std.testing.expectError(error.TooManyArgs, tokenize(too_many, &args, &buf));
}

test "tokenizer caps line length" {
    var args: [max_args][]const u8 = undefined;
    var buf: [max_line_len]u8 = undefined;

    const long = try std.testing.allocator.alloc(u8, max_line_len + 1);
    defer std.testing.allocator.free(long);
    @memset(long, 'a');
    try std.testing.expectError(error.LineTooLong, tokenize(long, &args, &buf));
}
