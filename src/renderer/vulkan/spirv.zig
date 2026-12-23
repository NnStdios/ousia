//! Edits compiled shaders.

const std = @import("std");

const header_words = 5;
const op_constant_true = 41;
const op_constant_false = 42;
const op_spec_constant_true = 48;
const op_spec_constant_false = 49;
const op_decorate = 71;
const decoration_spec_id = 1;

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

test "a module cut short is left alone" {
    const gpa = std.testing.allocator;
    const words = test_header ++ [_]u32{ 4 << 16 | op_decorate, 8 };
    for ([_][]const u32{ &words, words[0..3], &.{} }) |cut| {
        const result = try frozen(gpa, cut, 0, true);
        defer gpa.free(result);
        try std.testing.expectEqualSlices(u32, cut, result);
    }
}
