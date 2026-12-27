//! Particles of one emitter, all born at once.

const core = @import("core");
const ParticleEmitter = @import("ParticleEmitter.zig");

/// Plain data; copy freely.
pub const ParticleBurst = @This();

/// Its texture must stay alive while the particles do.
emitter: ParticleEmitter,
/// Where they fly out from, world metres.
origin: core.math.Vec3,
/// What all of them start with besides their emitter's speed, m/s, such as the wind's.
velocity: core.math.Vec3 = .zero,
/// The same seed, emitter, and origin give the same particles.
seed: u32,
