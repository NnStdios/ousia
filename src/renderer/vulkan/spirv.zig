//! Edits compiled shaders.

const std = @import("std");
const shaders = @import("shaders");

const header_words = 5;
const op_name = 5;
const op_member_name = 6;
const op_line = 8;
const op_entry_point = 15;
const op_execution_mode = 16;
const op_capability = 17;
const op_constant_true = 41;
const op_constant_false = 42;
const op_spec_constant_true = 48;
const op_spec_constant_false = 49;
const op_function = 54;
const op_function_call = 57;
const op_store = 62;
const op_copy_memory = 63;
const op_copy_memory_sized = 64;
const op_decorate = 71;
const op_member_decorate = 72;
const op_image_write = 99;
const op_control_barrier = 224;
const op_memory_barrier = 225;
const op_atomic_store = 228;
const op_loop_merge = 246;
const op_selection_merge = 247;
const op_label = 248;
const op_branch_conditional = 250;
const op_switch = 251;
const op_execution_mode_id = 331;
const op_decorate_id = 332;
const decoration_spec_id = 1;
const capability_ray_query = 4472;

/// A copy of the SPIR-V module `words` whose boolean specialization constant
/// `constant_id` is the plain constant `value`, or no different without one
/// or when broken. Owned by the caller.
pub fn frozen(gpa: std.mem.Allocator, words: []const u32, constant_id: u32, value: bool) std.mem.Allocator.Error![]u32 {
    var result: std.ArrayList(u32) = try .initCapacity(gpa, words.len);
    errdefer result.deinit(gpa);
    var decorated: ?u32 = null;
    var at: usize = @min(header_words, words.len);
    result.appendSliceAssumeCapacity(words[0..at]);
    while (at < words.len) {
        const length = words[at] >> 16;
        // The driver refuses a broken one with a message of its own.
        if (length == 0 or length > words.len - at) break;
        const instruction = words[at..][0..length];
        at += length;
        switch (instruction[0] & 0xffff) {
            op_decorate => if (length == 4 and instruction[2] == decoration_spec_id and instruction[3] == constant_id) {
                decorated = instruction[1];
                continue;
            },
            // Its type, then its id; decorations come before all constants.
            op_spec_constant_true, op_spec_constant_false => if (length == 3 and instruction[2] == decorated) {
                const op: u32 = if (value) op_constant_true else op_constant_false;
                result.appendSliceAssumeCapacity(&.{ 3 << 16 | op, instruction[1], instruction[2] });
                continue;
            },
            else => {},
        }
        result.appendSliceAssumeCapacity(instruction);
    }
    result.appendSliceAssumeCapacity(words[at..]);
    return result.toOwnedSlice(gpa);
}

/// A copy of the SPIR-V module `words` with only the entry point `name` and
/// the functions it calls, or no different when it has none of that name or is
/// broken. Drivers read a whole module for each pipeline, so one holding many
/// large entry points costs all of them every time. Owned by the caller.
pub fn onlyEntry(gpa: std.mem.Allocator, words: []const u32, name: []const u8) std.mem.Allocator.Error![]u32 {
    const entry = findEntry(words, name) orelse return gpa.dupe(u32, words);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const id_count = words[3];
    var kept: std.DynamicBitSetUnmanaged = try .initEmpty(arena.allocator(), id_count);
    try keepCalled(arena.allocator(), words, entry, &kept);
    const gone = try resultsOfOthers(arena.allocator(), words, kept);

    var result: std.ArrayList(u32) = try .initCapacity(gpa, words.len);
    errdefer result.deinit(gpa);
    result.appendSliceAssumeCapacity(words[0..header_words]);
    var is_kept = true;
    var each: Instructions = .{ .words = words };
    while (each.next()) |instruction| {
        switch (opcode(instruction)) {
            op_function => is_kept = kept.isSet(instruction[2]),
            op_entry_point => if (instruction[2] != entry) continue,
            op_execution_mode, op_execution_mode_id => if (instruction[1] != entry) continue,
            op_name, op_member_name, op_decorate, op_member_decorate, op_decorate_id => if (gone.isSet(instruction[1])) continue,
            else => {},
        }
        if (is_kept) result.appendSliceAssumeCapacity(instruction);
    }
    return result.toOwnedSlice(gpa);
}

/// The instructions of a module, up to where it is broken.
const Instructions = struct {
    words: []const u32,
    at: usize = header_words,

    fn next(each: *Instructions) ?[]const u32 {
        if (each.at >= each.words.len) return null;
        const length = each.words[each.at] >> 16;
        if (length == 0 or length > each.words.len - each.at) return null;
        defer each.at += length;
        return each.words[each.at..][0..length];
    }
};

fn opcode(instruction: []const u32) u32 {
    return instruction[0] & 0xffff;
}

/// The function of the entry point `name`; null without one, or when
/// the module is cut short or names a function past its bound.
fn findEntry(words: []const u32, name: []const u8) ?u32 {
    if (words.len < header_words) return null;
    const id_count = words[3];
    var found: ?u32 = null;
    var each: Instructions = .{ .words = words };
    while (each.next()) |instruction| {
        const ids: []const u32 = switch (opcode(instruction)) {
            op_entry_point => if (instruction.len < 4) return null else instruction[2..3],
            op_function_call => if (instruction.len < 4) return null else instruction[2..4],
            op_function => if (instruction.len < 3) return null else instruction[2..3],
            op_execution_mode, op_execution_mode_id, op_name, op_member_name, op_decorate, op_member_decorate, op_decorate_id => if (instruction.len < 2) return null else instruction[1..2],
            else => &.{},
        };
        for (ids) |id| if (id >= id_count) return null;
        if (opcode(instruction) != op_entry_point) continue;
        const text = std.mem.sliceTo(std.mem.sliceAsBytes(instruction[3..]), 0);
        if (std.mem.eql(u8, text, name)) found = instruction[2];
    }
    return if (each.at == words.len) found else null;
}

/// Marks `entry` and every function it calls, however deep, in `kept`.
fn keepCalled(gpa: std.mem.Allocator, words: []const u32, entry: u32, kept: *std.DynamicBitSetUnmanaged) std.mem.Allocator.Error!void {
    kept.set(entry);
    var left: std.ArrayList(u32) = .empty;
    defer left.deinit(gpa);
    try left.append(gpa, entry);
    while (left.pop()) |function| {
        var is_inside = false;
        var each: Instructions = .{ .words = words };
        while (each.next()) |instruction| switch (opcode(instruction)) {
            op_function => is_inside = instruction[2] == function,
            op_function_call => if (is_inside and !kept.isSet(instruction[3])) {
                kept.set(instruction[3]);
                try left.append(gpa, instruction[3]);
            },
            else => {},
        };
    }
}

/// The ids made by functions not in `kept`, those functions among them.
fn resultsOfOthers(gpa: std.mem.Allocator, words: []const u32, kept: std.DynamicBitSetUnmanaged) std.mem.Allocator.Error!std.DynamicBitSetUnmanaged {
    var results: std.DynamicBitSetUnmanaged = try .initEmpty(gpa, kept.bit_length);
    var is_dropped = false;
    var each: Instructions = .{ .words = words };
    while (each.next()) |instruction| {
        if (opcode(instruction) == op_function) is_dropped = !kept.isSet(instruction[2]);
        if (is_dropped) if (resultOf(instruction)) |id| if (id < results.bit_length) results.set(id);
    }
    return results;
}

/// The id an instruction inside a function makes, null for none.
fn resultOf(instruction: []const u32) ?u32 {
    return switch (opcode(instruction)) {
        op_line, op_store, op_copy_memory, op_copy_memory_sized, op_image_write => null,
        op_control_barrier, op_memory_barrier, op_atomic_store => null,
        op_loop_merge, op_selection_merge, op_branch_conditional, op_switch => null,
        op_label => if (instruction.len > 1) instruction[1] else null,
        // After its type.
        else => if (instruction.len > 2) instruction[2] else null,
    };
}

/// Whether a device must have ray queries to load the module `words`.
fn needsRayQueries(words: []const u32) bool {
    var each: Instructions = .{ .words = words };
    while (each.next()) |instruction| {
        if (opcode(instruction) == op_capability and instruction[1] == capability_ray_query) return true;
    }
    return false;
}

test "only the traced modules need ray queries, so GPUs without them can load the rest" {
    inline for (.{ "mesh", "skinned", "world" }) |name| {
        try std.testing.expect(!needsRayQueries(@ptrCast(&@field(shaders, name))));
        try std.testing.expect(needsRayQueries(@ptrCast(&@field(shaders, name ++ "_traced"))));
    }
}

const test_header = [header_words]u32{ 0x07230203, 0x10600, 0, 100, 0 };

test "only the constant asked for is frozen, and loses its decoration" {
    const gpa = std.testing.allocator;
    const other = [_]u32{ 4 << 16 | op_decorate, 7, decoration_spec_id, 1 };
    const wanted = [_]u32{ 4 << 16 | op_decorate, 8, decoration_spec_id, 0 };
    const other_constant = [_]u32{ 3 << 16 | op_spec_constant_false, 2, 7 };
    const words = test_header ++ wanted ++ other ++ other_constant ++ [_]u32{ 3 << 16 | op_spec_constant_false, 2, 8 };
    for ([_]bool{ false, true }, [_]u32{ op_constant_false, op_constant_true }) |value, op| {
        const result = try frozen(gpa, &words, 0, value);
        defer gpa.free(result);
        try std.testing.expectEqualSlices(u32, &(test_header ++ other ++ other_constant ++ [_]u32{ 3 << 16 | op, 2, 8 }), result);
    }
    const untouched = try frozen(gpa, &words, 2, true);
    defer gpa.free(untouched);
    try std.testing.expectEqualSlices(u32, &words, untouched);
}

fn testEntry(function: u32, letter: u8) [4]u32 {
    return .{ 4 << 16 | op_entry_point, 4, function, letter };
}

/// A function calling `callee`, that decorates what the call gives.
fn testFunction(function: u32, callee: u32, made: u32) [16]u32 {
    return .{ 5 << 16 | op_function, 1, function, 0, 2 } ++ .{ 2 << 16 | op_label, made + 1 } ++
        .{ 4 << 16 | op_function_call, 1, made, callee } ++ .{ 3 << 16 | op_store, 3, 4 } ++ .{1 << 16 | 253} ++ .{1 << 16 | 56};
}

test "only one entry point is kept, with what it calls, and nothing said of the rest" {
    const gpa = std.testing.allocator;
    const mode_a = [_]u32{ 3 << 16 | op_execution_mode, 10, 7 };
    const mode_b = [_]u32{ 3 << 16 | op_execution_mode, 20, 7 };
    // 4 is a global that the functions store.
    const global = [_]u32{ 3 << 16 | op_decorate, 4, 0 };
    const of_a = [_]u32{ 3 << 16 | op_decorate, 40, 42 } ++ [_]u32{ 3 << 16 | op_name, 30, 'h' };
    const of_b = [_]u32{ 3 << 16 | op_decorate, 50, 42 } ++ [_]u32{ 3 << 16 | op_name, 20, 'b' } ++ [_]u32{ 3 << 16 | op_name, 51, 'l' };
    const helper = testFunction(30, 30, 60);
    const words = test_header ++ testEntry(10, 'a') ++ testEntry(20, 'b') ++ mode_a ++ mode_b ++ global ++ of_a ++ of_b ++
        testFunction(20, 30, 50) ++ helper ++ testFunction(10, 30, 40);
    const a = try onlyEntry(gpa, &words, "a");
    defer gpa.free(a);
    try std.testing.expectEqualSlices(u32, &(test_header ++ testEntry(10, 'a') ++ mode_a ++ global ++ of_a ++ helper ++ testFunction(10, 30, 40)), a);
    const missing = try onlyEntry(gpa, &words, "c");
    defer gpa.free(missing);
    try std.testing.expectEqualSlices(u32, &words, missing);
    const broken = try onlyEntry(gpa, words[0 .. words.len - 3], "a");
    defer gpa.free(broken);
    try std.testing.expectEqualSlices(u32, words[0 .. words.len - 3], broken);
}

test "a module cut short is left alone" {
    const gpa = std.testing.allocator;
    const words = test_header ++ [_]u32{ 4 << 16 | op_decorate, 8 };
    for ([_][]const u32{ &words, words[0..3], &.{} }) |cut| {
        const result = try frozen(gpa, cut, 0, true);
        defer gpa.free(result);
        try std.testing.expectEqualSlices(u32, cut, result);
    }
}
