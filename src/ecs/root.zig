//! The entity-component store, over whatever components a game declares.

/// A generational entity handle.
pub const Entity = @import("Entity.zig").Entity;

/// The entity-component store over a comptime component set.
pub const Ecs = @import("ecs.zig").Ecs;

test {
    _ = @import("sparse_set.zig");
    _ = @import("ecs.zig");
}
