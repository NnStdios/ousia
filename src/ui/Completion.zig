//! Tab completion: the command and cvar names that start with a prefix.

const std = @import("std");
const core = @import("core");

/// Holds the latest matches; free with `deinit`. Matches borrow names from
/// the registries, so use them before any command or cvar is added.
pub const Completion = @This();

gpa: std.mem.Allocator,
/// Sorted, without duplicates.
matches: std.ArrayList([]const u8) = .empty,

/// No matches yet.
pub fn init(gpa: std.mem.Allocator) Completion {
    return .{ .gpa = gpa };
}

/// Frees the match list.
pub fn deinit(completion: *Completion) void {
    completion.matches.deinit(completion.gpa);
}

/// Replaces the matches with every command and cvar name starting with
/// `prefix` (case-sensitive, like the names themselves).
pub fn gather(completion: *Completion, prefix: []const u8, commands: *const core.CommandRegistry) std.mem.Allocator.Error!void {
    completion.matches.clearRetainingCapacity();
    try completion.addMatching(prefix, commands.commands.keys());
    try completion.addMatching(prefix, commands.cvars.cvars.keys());
    std.mem.sort([]const u8, completion.matches.items, {}, lessThan);
}

fn addMatching(completion: *Completion, prefix: []const u8, names: []const []const u8) std.mem.Allocator.Error!void {
    for (names) |name| {
        if (std.mem.startsWith(u8, name, prefix)) try completion.matches.append(completion.gpa, name);
    }
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// What the matches have in common: the whole name for a single match,
/// empty when there are none.
pub fn commonPrefix(completion: *const Completion) []const u8 {
    const matches = completion.matches.items;
    if (matches.len == 0) return "";
    var len = matches[0].len;
    for (matches[1..]) |name| len = @min(len, std.mem.indexOfDiff(u8, matches[0][0..len], name) orelse len);
    return matches[0][0..len];
}

fn noop(_: *core.CommandRegistry, _: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {}

test "commands and cvars are matched by prefix, sorted, with their common start" {
    var cvars = core.CvarRegistry.init(std.testing.allocator);
    defer cvars.deinit();
    _ = try cvars.register(.{ .name = "window_mode", .default = .{ .integer = 0 } });
    _ = try cvars.register(.{ .name = "window_width", .default = .{ .integer = 0 } });
    var commands = core.CommandRegistry.init(std.testing.allocator, &cvars);
    defer commands.deinit();
    try commands.register(.{ .name = "window_restart", .handler = noop });
    try commands.register(.{ .name = "echo", .handler = noop });
    var completion = Completion.init(std.testing.allocator);
    defer completion.deinit();

    try completion.gather("window_", &commands);
    try std.testing.expectEqual(3, completion.matches.items.len);
    try std.testing.expectEqualStrings("window_mode", completion.matches.items[0]);
    try std.testing.expectEqualStrings("window_restart", completion.matches.items[1]);
    try std.testing.expectEqualStrings("window_", completion.commonPrefix());

    try completion.gather("e", &commands);
    try std.testing.expectEqualStrings("echo", completion.commonPrefix());

    try completion.gather("nothing", &commands);
    try std.testing.expectEqual(0, completion.matches.items.len);
    try std.testing.expectEqualStrings("", completion.commonPrefix());
}

test "the common start stops at the first difference" {
    var completion = Completion.init(std.testing.allocator);
    defer completion.deinit();
    try completion.addMatching("", &.{ "sv_tick_rate", "sv_tick", "sv_gravity" });
    try std.testing.expectEqualStrings("sv_", completion.commonPrefix());
    completion.matches.clearRetainingCapacity();
    try completion.addMatching("", &.{ "sv_tick_rate", "sv_tick" });
    try std.testing.expectEqualStrings("sv_tick", completion.commonPrefix());
}
