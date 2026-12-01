//! How far a warm-up has come; see `Renderer.warmUp`.

/// Plain data.
pub const WarmUpProgress = @This();

/// Compiled, of `total`.
done: u32 = 0,
/// Grows when more is asked for, and starts over once everything was done.
total: u32 = 0,

/// Whether nothing is left to compile, as when nothing was asked for.
pub fn isDone(progress: WarmUpProgress) bool {
    return progress.done == progress.total;
}

/// 0 to 1, for a loading bar.
pub fn fraction(progress: WarmUpProgress) f32 {
    if (progress.total == 0) return 1;
    return @as(f32, @floatFromInt(progress.done)) / @as(f32, @floatFromInt(progress.total));
}
