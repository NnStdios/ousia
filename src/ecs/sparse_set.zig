//! Storage for one component type: values packed densely, found through a
//! sparse array indexed by entity slot.

const std = @import("std");
const Entity = @import("Entity.zig").Entity;

/// One component type's values. Lookup, insert, and remove are O(1); remove
/// moves the last value into the gap, so dense order is not stable. Owns its
/// arrays; free with `deinit`. Does not check that entities are alive.
pub fn SparseSet(comptime T: type) type {
    return struct {
        const Self = @This();

        const absent = std.math.maxInt(u32);

        /// The dense position of each entity slot's value, or `absent`.
        sparse: std.ArrayList(u32) = .empty,
        /// The owner of each value, in the same order as `values`.
        entities: std.ArrayList(Entity) = .empty,
        values: std.ArrayList(T) = .empty,

        pub const empty: Self = .{};

        pub fn deinit(set: *Self, gpa: std.mem.Allocator) void {
            set.sparse.deinit(gpa);
            set.entities.deinit(gpa);
            set.values.deinit(gpa);
        }

        /// How many entities have this component.
        pub fn count(set: *const Self) usize {
            return set.values.items.len;
        }

        /// The dense position of `entity`'s value, if it has one.
        fn find(set: *const Self, entity: Entity) ?u32 {
            if (entity.index >= set.sparse.items.len) return null;
            const position = set.sparse.items[entity.index];
            if (position == absent) return null;
            // A slot reused by a newer entity still points at the old owner's value until it is removed.
            if (set.entities.items[position].generation != entity.generation) return null;
            return position;
        }

        pub fn contains(set: *const Self, entity: Entity) bool {
            return set.find(entity) != null;
        }

        /// `entity`'s value; valid until the next `put` of a new entity or `remove`.
        pub fn get(set: *Self, entity: Entity) ?*T {
            const position = set.find(entity) orelse return null;
            return &set.values.items[position];
        }

        /// Sets `entity`'s value, adding it when absent.
        pub fn put(set: *Self, gpa: std.mem.Allocator, entity: Entity, value: T) std.mem.Allocator.Error!void {
            if (set.get(entity)) |existing| {
                existing.* = value;
                return;
            }
            if (entity.index >= set.sparse.items.len) {
                try set.sparse.appendNTimes(gpa, absent, entity.index + 1 - set.sparse.items.len);
            }
            try set.entities.ensureUnusedCapacity(gpa, 1);
            try set.values.ensureUnusedCapacity(gpa, 1);
            set.sparse.items[entity.index] = @intCast(set.values.items.len);
            set.entities.appendAssumeCapacity(entity);
            set.values.appendAssumeCapacity(value);
        }

        /// Removes `entity`'s value; false when it had none.
        pub fn remove(set: *Self, entity: Entity) bool {
            const position = set.find(entity) orelse return false;
            set.sparse.items[entity.index] = absent;
            _ = set.entities.swapRemove(position);
            _ = set.values.swapRemove(position);
            if (position < set.entities.items.len) {
                set.sparse.items[set.entities.items[position].index] = position;
            }
            return true;
        }
    };
}

fn slot(index: u32) Entity {
    return .{ .index = index, .generation = 0 };
}

test "removing from the middle keeps every other value findable" {
    const gpa = std.testing.allocator;
    var set: SparseSet(u32) = .empty;
    defer set.deinit(gpa);
    for (0..5) |i| try set.put(gpa, slot(@intCast(i * 3)), @intCast(i));
    try std.testing.expect(set.remove(slot(3)));
    try std.testing.expect(!set.remove(slot(3)));
    try std.testing.expectEqual(4, set.count());
    try std.testing.expect(!set.contains(slot(3)));
    for ([_]u32{ 0, 2, 3, 4 }) |i| try std.testing.expectEqual(i, set.get(slot(i * 3)).?.*);
}

test "a value is not found through a newer handle to the same slot" {
    const gpa = std.testing.allocator;
    var set: SparseSet(u8) = .empty;
    defer set.deinit(gpa);
    try set.put(gpa, slot(1), 7);
    try std.testing.expect(!set.contains(.{ .index = 1, .generation = 1 }));
    try std.testing.expect(!set.remove(.{ .index = 1, .generation = 1 }));
}

test "tag components take no value storage" {
    const gpa = std.testing.allocator;
    var set: SparseSet(void) = .empty;
    defer set.deinit(gpa);
    try set.put(gpa, slot(0), {});
    try set.put(gpa, slot(2), {});
    try std.testing.expect(set.remove(slot(0)));
    try std.testing.expect(set.contains(slot(2)));
}
