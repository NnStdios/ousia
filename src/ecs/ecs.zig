//! The entity-component store: generational entities and one sparse set
//! per component type, declared at comptime.

const std = @import("std");
const Entity = @import("Entity.zig").Entity;
const SparseSet = @import("sparse_set.zig").SparseSet;

/// An ECS over `Components`, a struct whose fields name the component
/// types, e.g. `Ecs(struct { position: Vec3, velocity: Vec3, frozen: void })`.
/// Components are plain data; `void` fields are tags. Owns all storage; free
/// with `deinit`. Not thread-safe.
///
/// Stale handles are safe: `get` and `has` return null and false, `remove`
/// and `destroy` do nothing, and `add` returns `error.StaleEntity`. A slot's
/// generation wraps after 2^32 reuses, after which a very old handle could
/// match again.
pub fn Ecs(comptime Components: type) type {
    const names = @typeInfo(Components).@"struct".field_names;
    const types = @typeInfo(Components).@"struct".field_types;

    return struct {
        const Self = @This();

        /// Names one component type: a field of `Components`.
        pub const Component = std.meta.FieldEnum(Components);

        /// The value type of `component`.
        pub fn Value(comptime component: Component) type {
            return @FieldType(Components, @tagName(component));
        }

        pub const AddError = std.mem.Allocator.Error || error{StaleEntity};

        const Slot = struct {
            generation: u32 = 0,
            alive: bool = false,
        };

        const Sets = blk: {
            var set_types: [names.len]type = undefined;
            for (types, &set_types) |T, *Set| Set.* = SparseSet(T);
            break :blk @Struct(.auto, null, names, &set_types, &@splat(.{}));
        };

        gpa: std.mem.Allocator,
        slots: std.ArrayList(Slot) = .empty,
        /// Free slot indices; sized to hold every slot, so `destroy` never allocates.
        free: std.ArrayList(u32) = .empty,
        sets: Sets,

        pub fn init(gpa: std.mem.Allocator) Self {
            var sets: Sets = undefined;
            inline for (names) |name| @field(sets, name) = .empty;
            return .{ .gpa = gpa, .sets = sets };
        }

        pub fn deinit(ecs: *Self) void {
            inline for (names) |name| @field(ecs.sets, name).deinit(ecs.gpa);
            ecs.slots.deinit(ecs.gpa);
            ecs.free.deinit(ecs.gpa);
        }

        /// A new entity with no components, reusing a freed slot when there is one.
        pub fn create(ecs: *Self) std.mem.Allocator.Error!Entity {
            if (ecs.free.pop()) |index| {
                ecs.slots.items[index].alive = true;
                return .{ .index = index, .generation = ecs.slots.items[index].generation };
            }
            try ecs.free.ensureTotalCapacity(ecs.gpa, ecs.slots.items.len + 1);
            try ecs.slots.append(ecs.gpa, .{ .alive = true });
            return .{ .index = @intCast(ecs.slots.items.len - 1), .generation = 0 };
        }

        /// Removes `entity` and all its components; its handles go stale.
        pub fn destroy(ecs: *Self, entity: Entity) void {
            if (!ecs.isAlive(entity)) return;
            inline for (names) |name| _ = @field(ecs.sets, name).remove(entity);
            const slot = &ecs.slots.items[entity.index];
            slot.alive = false;
            slot.generation +%= 1;
            ecs.free.appendAssumeCapacity(entity.index);
        }

        pub fn isAlive(ecs: *const Self, entity: Entity) bool {
            if (entity.index >= ecs.slots.items.len) return false;
            const slot = ecs.slots.items[entity.index];
            return slot.alive and slot.generation == entity.generation;
        }

        /// How many entities are alive.
        pub fn count(ecs: *const Self) usize {
            return ecs.slots.items.len - ecs.free.items.len;
        }

        /// How many entities have `component`.
        pub fn countOf(ecs: *const Self, comptime component: Component) usize {
            return @field(ecs.sets, @tagName(component)).count();
        }

        /// Gives `entity` `component`, replacing its value if it has one.
        pub fn add(ecs: *Self, entity: Entity, comptime component: Component, value: Value(component)) AddError!void {
            if (!ecs.isAlive(entity)) return error.StaleEntity;
            try ecs.set(component).put(ecs.gpa, entity, value);
        }

        /// Takes `component` from `entity`; nothing happens when it has none.
        pub fn remove(ecs: *Self, entity: Entity, comptime component: Component) void {
            _ = ecs.set(component).remove(entity);
        }

        /// `entity`'s `component`. The pointer is valid until `component` is
        /// next added to a new entity or removed from any entity.
        pub fn get(ecs: *Self, entity: Entity, comptime component: Component) ?*Value(component) {
            return ecs.set(component).get(entity);
        }

        pub fn has(ecs: *const Self, entity: Entity, comptime component: Component) bool {
            return @field(ecs.sets, @tagName(component)).contains(entity);
        }

        fn set(ecs: *Self, comptime component: Component) *SparseSet(Value(component)) {
            return &@field(ecs.sets, @tagName(component));
        }

        /// The entities that have every component in `with`, walking the
        /// smallest of their sets. See `Query` for what may change meanwhile.
        pub fn query(ecs: *Self, comptime with: []const Component) Query(with) {
            comptime std.debug.assert(with.len > 0);
            var smallest: usize = 0;
            var smallest_count: usize = std.math.maxInt(usize);
            inline for (with, 0..) |component, i| {
                if (ecs.countOf(component) < smallest_count) {
                    smallest = i;
                    smallest_count = ecs.countOf(component);
                }
            }
            return .{ .ecs = ecs, .driver = smallest, .position = smallest_count };
        }

        /// Walks a set from its end, so while iterating it is safe to destroy
        /// the entity just returned, remove its components, or add components
        /// to any entity. Entities that gain a listed component meanwhile may
        /// or may not be visited; with one listed component they never are.
        /// Destroying *other* entities that have not been visited yet may skip
        /// or repeat entities; collect those and destroy them after.
        pub fn Query(comptime with: []const Component) type {
            return struct {
                ecs: *Self,
                /// Which of `with` is walked.
                driver: usize,
                /// One past the next dense position to look at.
                position: usize,

                pub fn next(q: *@This()) ?Entity {
                    q.position = @min(q.position, q.ecs.lengthOf(with, q.driver));
                    while (q.position > 0) {
                        q.position -= 1;
                        const entity = q.ecs.entityAt(with, q.driver, q.position);
                        if (q.ecs.hasAll(entity, with)) return entity;
                    }
                    return null;
                }
            };
        }

        fn lengthOf(ecs: *const Self, comptime with: []const Component, which: usize) usize {
            inline for (with, 0..) |component, i| {
                if (i == which) return ecs.countOf(component);
            }
            unreachable; // `which` is an index into `with`
        }

        fn entityAt(ecs: *const Self, comptime with: []const Component, which: usize, position: usize) Entity {
            inline for (with, 0..) |component, i| {
                if (i == which) return @field(ecs.sets, @tagName(component)).entities.items[position];
            }
            unreachable; // `which` is an index into `with`
        }

        fn hasAll(ecs: *const Self, entity: Entity, comptime with: []const Component) bool {
            inline for (with) |component| {
                if (!ecs.has(entity, component)) return false;
            }
            return true;
        }
    };
}

const Position = struct { x: f32, y: f32 };
const TestEcs = Ecs(struct { position: Position, health: i32, frozen: void });

fn collect(ecs: *TestEcs, comptime with: []const TestEcs.Component, out: []Entity) []Entity {
    var it = ecs.query(with);
    var n: usize = 0;
    while (it.next()) |entity| : (n += 1) out[n] = entity;
    return out[0..n];
}

fn contains(entities: []const Entity, wanted: Entity) bool {
    for (entities) |entity| if (entity.eql(wanted)) return true;
    return false;
}

test "a destroyed entity's handle goes stale, even once its slot is reused" {
    var ecs = TestEcs.init(std.testing.allocator);
    defer ecs.deinit();
    const old = try ecs.create();
    try ecs.add(old, .health, 100);
    ecs.destroy(old);
    const new = try ecs.create();
    try std.testing.expectEqual(old.index, new.index);
    try std.testing.expect(!ecs.isAlive(old));
    try std.testing.expect(ecs.isAlive(new));
    try std.testing.expectEqual(null, ecs.get(old, .health));
    try std.testing.expect(!ecs.has(new, .health));
    try std.testing.expectError(error.StaleEntity, ecs.add(old, .health, 1));
    ecs.destroy(old);
    try std.testing.expect(ecs.isAlive(new));
    try std.testing.expectEqual(1, ecs.count());
}

test "a handle from outside the ecs is not alive" {
    var ecs = TestEcs.init(std.testing.allocator);
    defer ecs.deinit();
    const entity = try ecs.create();
    try std.testing.expect(!ecs.isAlive(.{ .index = entity.index + 1, .generation = 0 }));
    try std.testing.expect(!ecs.isAlive(.{ .index = entity.index, .generation = 1 }));
}

test "add replaces, remove takes one component, destroy takes all" {
    var ecs = TestEcs.init(std.testing.allocator);
    defer ecs.deinit();
    const entity = try ecs.create();
    try ecs.add(entity, .health, 100);
    try ecs.add(entity, .health, 50);
    try ecs.add(entity, .frozen, {});
    try ecs.add(entity, .position, .{ .x = 1, .y = 2 });
    try std.testing.expectEqual(50, ecs.get(entity, .health).?.*);
    try std.testing.expectEqual(1, ecs.countOf(.health));
    ecs.remove(entity, .frozen);
    ecs.remove(entity, .frozen);
    try std.testing.expect(!ecs.has(entity, .frozen));
    try std.testing.expect(ecs.has(entity, .position));
    ecs.destroy(entity);
    try std.testing.expectEqual(0, ecs.countOf(.health));
    try std.testing.expectEqual(0, ecs.countOf(.position));
}

test "a query returns exactly the entities with every listed component" {
    var ecs = TestEcs.init(std.testing.allocator);
    defer ecs.deinit();
    var both: [3]Entity = undefined;
    for (&both, 0..) |*entity, i| {
        entity.* = try ecs.create();
        try ecs.add(entity.*, .position, .{ .x = @floatFromInt(i), .y = 0 });
        try ecs.add(entity.*, .health, @intCast(i));
    }
    for (0..5) |_| try ecs.add(try ecs.create(), .position, .{ .x = 0, .y = 0 });
    try ecs.add(try ecs.create(), .health, 0);

    var buffer: [16]Entity = undefined;
    const found = collect(&ecs, &.{ .position, .health }, &buffer);
    try std.testing.expectEqual(both.len, found.len);
    for (both) |entity| try std.testing.expect(contains(found, entity));
    try std.testing.expectEqual(8, collect(&ecs, &.{.position}, &buffer).len);
    try std.testing.expectEqual(0, collect(&ecs, &.{ .health, .frozen }, &buffer).len);
}

test "destroying the current entity during a query visits every other entity once" {
    var ecs = TestEcs.init(std.testing.allocator);
    defer ecs.deinit();
    for (0..10) |i| {
        const entity = try ecs.create();
        try ecs.add(entity, .health, @intCast(i));
    }
    var visited: [10]u32 = @splat(0);
    var it = ecs.query(&.{.health});
    while (it.next()) |entity| {
        const health = ecs.get(entity, .health).?.*;
        visited[@intCast(health)] += 1;
        if (@rem(health, 2) == 0) ecs.destroy(entity) else ecs.remove(entity, .health);
    }
    for (visited) |times| try std.testing.expectEqual(1, times);
    try std.testing.expectEqual(0, ecs.countOf(.health));
    try std.testing.expectEqual(5, ecs.count());
}

test "entities that gain the walked component during a query are not visited" {
    var ecs = TestEcs.init(std.testing.allocator);
    defer ecs.deinit();
    for (0..3) |_| try ecs.add(try ecs.create(), .health, 1);
    var visits: usize = 0;
    var it = ecs.query(&.{.health});
    while (it.next()) |_| {
        visits += 1;
        try ecs.add(try ecs.create(), .health, 2);
    }
    try std.testing.expectEqual(3, visits);
    try std.testing.expectEqual(6, ecs.countOf(.health));
}
