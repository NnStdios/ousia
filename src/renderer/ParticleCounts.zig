//! How many particles there are, for a profiler or a test.

/// Plain data, a few frames old, as the GPU does the counting.
pub const ParticleCounts = @This();

/// Those living, drawn or not.
alive: u32 = 0,
/// Those drawn, or behind something; once for each scene showing them.
visible: u32 = 0,
/// Never born for want of room, since particles were last cleared.
dropped: u32 = 0,
