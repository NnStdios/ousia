//! A generational entity handle.

const std = @import("std");

/// Plain data, safe to copy, store, and send over the wire. A handle goes
/// stale when its entity is destroyed; the `Ecs` then ignores it.
pub const Entity = extern struct {
    /// The slot this entity occupies; reused after a destroy.
    index: u32,
    /// Bumped each time the slot is freed, so old handles stop matching.
    generation: u32,

    /// True when both handles name the same entity.
    pub fn eql(a: Entity, b: Entity) bool {
        return a.index == b.index and a.generation == b.generation;
    }
};

comptime {
    std.debug.assert(@sizeOf(Entity) == 8);
}
