//! Something moving that particles collide with, such as a player or a door.

const core = @import("core");

/// Plain data; copy freely.
pub const ParticleShape = @This();

pub const Form = union(enum) {
    /// A ball of this radius, m.
    sphere: f32,
    /// A box of this half size, m.
    box: core.math.Vec3,
    /// Which of the moving meshes given to `ParticleWorld.init`.
    mesh: u32,
};

/// Tells it from the others from one frame to the next, so particles are
/// pushed by how it moved; one not there last frame stood still.
id: u32,
form: Form,
/// Where its middle, or its mesh's origin, is drawn.
pose: core.math.Pose,
