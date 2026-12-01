const std = @import("std");
const Duration = std.Io.Duration;

/// A smoothed round-trip time estimate with its variation, updated from
/// samples as QUIC does it (RFC 9002, section 5). The peer's reported ack
/// delay is taken out of each sample, so the estimate is the network's
/// alone, whatever rate either side sends at.
pub const RoundTripTime = @This();

/// Smoothed round-trip time; zero before the first sample.
smoothed: Duration = .zero,
/// Smoothed mean deviation of the samples from `smoothed`: the jitter.
variation: Duration = .zero,
/// Lowest sample seen, before taking out ack delay.
min: Duration = .zero,
/// The newest sample, after taking out ack delay.
latest: Duration = .zero,
sample_count: u32 = 0,

pub const empty: RoundTripTime = .{};

/// Adds a sample: `measured` from sending a packet to receiving its ack, and
/// the `ack_delay` the peer reports holding it before acking. The delay is
/// trusted only as far as it keeps the sample at or above `min`, so a peer
/// cannot report its way to a smaller round trip than the fastest one seen.
pub fn addSample(rtt: *RoundTripTime, measured: Duration, ack_delay: Duration) void {
    std.debug.assert(measured.nanoseconds >= 0 and ack_delay.nanoseconds >= 0);
    if (rtt.sample_count == 0) {
        rtt.min = measured;
        rtt.latest = measured;
        rtt.smoothed = measured;
        rtt.variation = .{ .nanoseconds = @divTrunc(measured.nanoseconds, 2) };
        rtt.sample_count = 1;
        return;
    }
    rtt.min = .{ .nanoseconds = @min(rtt.min.nanoseconds, measured.nanoseconds) };
    rtt.latest = if (measured.nanoseconds >= rtt.min.nanoseconds + ack_delay.nanoseconds)
        .{ .nanoseconds = measured.nanoseconds - ack_delay.nanoseconds }
    else
        measured;
    const deviation: i96 = @intCast(@abs(rtt.smoothed.nanoseconds - rtt.latest.nanoseconds));
    rtt.variation = .{ .nanoseconds = @divTrunc(3 * rtt.variation.nanoseconds + deviation, 4) };
    rtt.smoothed = .{ .nanoseconds = @divTrunc(7 * rtt.smoothed.nanoseconds + rtt.latest.nanoseconds, 8) };
    rtt.sample_count +|= 1;
}

const testing = std.testing;

fn ms(milliseconds: i64) Duration {
    return .fromMilliseconds(milliseconds);
}

test "the first sample sets the estimate, with half of it as variation" {
    var rtt: RoundTripTime = .empty;
    rtt.addSample(ms(80), ms(10));
    try testing.expectEqual(ms(80), rtt.smoothed);
    try testing.expectEqual(ms(40), rtt.variation);
    try testing.expectEqual(ms(80), rtt.min);
}

test "ack delay is taken out of later samples, and steady samples converge with no variation" {
    var rtt: RoundTripTime = .empty;
    rtt.addSample(ms(60), .zero);
    for (0..200) |_| rtt.addSample(ms(110), ms(10));
    try testing.expectEqual(ms(100), rtt.latest);
    try testing.expect(@abs(rtt.smoothed.nanoseconds - ms(100).nanoseconds) < std.time.ns_per_us);
    try testing.expect(rtt.variation.nanoseconds < std.time.ns_per_us);
    try testing.expectEqual(ms(60), rtt.min);
}

test "an ack delay that would put the sample below the minimum is ignored" {
    var rtt: RoundTripTime = .empty;
    rtt.addSample(ms(50), .zero);
    rtt.addSample(ms(60), ms(40));
    try testing.expectEqual(ms(60), rtt.latest);
}

test "jittery samples raise the variation" {
    var rtt: RoundTripTime = .empty;
    rtt.addSample(ms(50), .zero);
    for (0..100) |i| rtt.addSample(if (i % 2 == 0) ms(40) else ms(60), .zero);
    try testing.expect(rtt.variation.nanoseconds > ms(8).nanoseconds);
    try testing.expect(@abs(rtt.smoothed.nanoseconds - ms(50).nanoseconds) < ms(3).nanoseconds);
}
