//! Retries of requests the server refused without running them, and the
//! waits between them.

const std = @import("std");
const types = @import("types.zig");

/// How often a request the server refused without running it is sent
/// again. Only a refusal whose status is overloaded or unavailable and whose
/// body says ran = no is retried, and a limit with reason start_rate or
/// starts_busy, which pass in moments: the server says it never ran, so resending
/// is safe for any operation, writes included. Each retry is a new request
/// with a new request id; the server routes it afresh.
pub const RetryPolicy = struct {
    /// Tries in all, the first included; 1 (or 0) turns retrying off.
    /// Reasons start_rate, starts_busy and keys_behind pass in moments: they
    /// are retried for 5 seconds, or the client's timeout if shorter,
    /// whatever the number of tries.
    max_attempts: u32 = 4,
    /// Ceiling of the first wait; each later ceiling doubles, up to
    /// max_backoff_ms. Each wait is uniform in [0, ceiling].
    initial_backoff_ms: u64 = 50,
    max_backoff_ms: u64 = 1_000,

    /// The policy with max_backoff_ms raised to initial_backoff_ms if it was
    /// below it, so the ceiling only ever grows.
    pub fn normalized(self: RetryPolicy) RetryPolicy {
        var p = self;
        p.max_backoff_ms = @max(p.max_backoff_ms, p.initial_backoff_ms);
        return p;
    }
};

/// `ms` in nanoseconds, saturating: a huge backoff setting waits very long
/// rather than overflowing.
pub fn nsFromMs(ms: u64) u64 {
    return ms *| std.time.ns_per_ms;
}

/// Whether an answer with `status` and the refusal body's `ran` and
/// `reason` is one the server says it didn't run, of a kind worth sending
/// again. A halted shard's refusal isn't: it takes no writes until an
/// operator repairs it. Nor is a group read at its held cap: it clears
/// as the group's records are acked, nacked or removed, or, at the
/// shard's cap, as any of the shard's groups and queues, this one
/// included, drain; not by reading again. Nor is a `ran`
/// this SDK predates: only `no` is safe to resend. Of the limits, only the
/// two on starting runs pass by themselves.
pub fn isRefusedUnrun(status: types.StatusCode, ran: types.Ran, reason: types.Reason) bool {
    if (status == .limit) return ran == .no and (reason == .start_rate or reason == .starts_busy);
    return (status == .overloaded or status == .unavailable) and ran == .no and reason != .shard_halted and reason != .group_held_full;
}

/// How long a refusal that passes by itself is waited out. Tests shorten it.
pub var passes_within_ms: u64 = 5_000;

/// Whether a refusal the server didn't run is of a kind that passes in
/// moments, with nothing for anyone to do.
pub fn passesSoon(reason: types.Reason) bool {
    return reason == .start_rate or reason == .starts_busy or reason == .keys_behind;
}

/// Milliseconds since `timer` started.
pub fn elapsedMs(timer: *std.time.Timer) u64 {
    return timer.read() / std.time.ns_per_ms;
}

/// A capped, doubling, fully jittered wait.
pub const Backoff = struct {
    initial_ms: u64,
    max_ms: u64,
    ceiling_ms: u64 = 0,

    /// Ceilings start at initial_ms and double up to max_ms (raised to
    /// initial_ms if below it).
    pub fn init(initial_ms: u64, max_ms: u64) Backoff {
        return .{ .initial_ms = initial_ms, .max_ms = @max(max_ms, initial_ms) };
    }

    /// The next wait in ms; doubles the ceiling for the one after.
    pub fn next(self: *Backoff, rand: std.Random) u64 {
        if (self.ceiling_ms == 0) self.ceiling_ms = self.initial_ms;
        const d = rand.uintAtMost(u64, self.ceiling_ms);
        self.ceiling_ms = @min(self.ceiling_ms *| 2, self.max_ms);
        return d;
    }

    /// Start the waits again from the initial ceiling.
    pub fn reset(self: *Backoff) void {
        self.ceiling_ms = 0;
    }
};

/// Worker poll loops wait this way after a failed poll, and start again
/// from the bottom after a poll that succeeds.
pub const worker_initial_backoff_ms: u64 = 100;
pub const worker_max_backoff_ms: u64 = 5_000;

pub fn workerBackoff() Backoff {
    return Backoff.init(worker_initial_backoff_ms, worker_max_backoff_ms);
}

/// A worker's registration and polls wait out a halted shard
/// this way, up to 30 s between tries, until an operator repairs it.
pub const halted_max_backoff_ms: u64 = 30_000;

pub fn haltedBackoff() Backoff {
    return Backoff.init(worker_initial_backoff_ms, halted_max_backoff_ms);
}

/// A generator seeded from the OS, so clients started together don't wait
/// in step.
pub fn seededPrng() std.Random.DefaultPrng {
    var seed: u64 = undefined;
    std.crypto.random.bytes(std.mem.asBytes(&seed));
    return std.Random.DefaultPrng.init(seed);
}

test "isRefusedUnrun: only overloaded or unavailable with ran = no, not a halted shard or a group at its held cap" {
    try std.testing.expect(isRefusedUnrun(.overloaded, .no, .shard_busy));
    try std.testing.expect(isRefusedUnrun(.unavailable, .no, .leader_unknown));
    try std.testing.expect(!isRefusedUnrun(.unavailable, .no, .shard_halted));
    try std.testing.expect(!isRefusedUnrun(.outcome_pending, .unknown, .shard_halted));
    try std.testing.expect(!isRefusedUnrun(.overloaded, .unknown, .shard_busy));
    try std.testing.expect(isRefusedUnrun(.overloaded, .no, .queue_full));
    try std.testing.expect(!isRefusedUnrun(.overloaded, .no, .group_held_full));
    try std.testing.expect(isRefusedUnrun(.overloaded, .no, @enumFromInt(999)));
    try std.testing.expect(!isRefusedUnrun(.overloaded, @enumFromInt(9), .shard_busy));
    try std.testing.expect(!isRefusedUnrun(.unavailable, .yes, .unclassified));
    try std.testing.expect(isRefusedUnrun(.limit, .no, .start_rate));
    try std.testing.expect(!isRefusedUnrun(.limit, .unknown, .start_rate));
    try std.testing.expect(isRefusedUnrun(.limit, .no, .starts_busy));
    try std.testing.expect(!isRefusedUnrun(.limit, .no, .memory_share));
    try std.testing.expect(!isRefusedUnrun(.conflict, .no, .unclassified));
    try std.testing.expect(!isRefusedUnrun(.internal_error, .no, .internal));
}

test "Backoff waits stay under their doubling ceiling" {
    var prng = std.Random.DefaultPrng.init(1);
    var b = Backoff.init(50, 1_000);
    const ceilings = [_]u64{ 50, 100, 200, 400, 800, 1_000, 1_000 };
    for (0..200) |_| {
        b.reset();
        for (ceilings) |c| try std.testing.expect(b.next(prng.random()) <= c);
    }
}

test "a policy with max below initial waits at most initial" {
    const p = (RetryPolicy{ .initial_backoff_ms = 100, .max_backoff_ms = 10 }).normalized();
    try std.testing.expectEqual(@as(u64, 100), p.max_backoff_ms);
    var prng = std.Random.DefaultPrng.init(2);
    var b = Backoff.init(p.initial_backoff_ms, p.max_backoff_ms);
    var top: u64 = 0;
    for (0..500) |_| {
        const d = b.next(prng.random());
        try std.testing.expect(d <= 100);
        top = @max(top, d);
        try std.testing.expectEqual(@as(u64, 100), b.ceiling_ms);
    }
    // The ceiling held at 100 rather than dropping to 10.
    try std.testing.expect(top > 10);
    // A zero-length wait is still a valid bound.
    var zero = Backoff.init(0, 0);
    try std.testing.expectEqual(@as(u64, 0), zero.next(prng.random()));
}

test "a huge backoff converts to nanoseconds without overflowing" {
    try std.testing.expectEqual(@as(u64, 50 * std.time.ns_per_ms), nsFromMs(50));
    try std.testing.expectEqual(std.math.maxInt(u64), nsFromMs(std.math.maxInt(u64)));
}

test "haltedBackoff's ceilings double from 100 ms to exactly 30 s, and never pass it" {
    var b = haltedBackoff();
    var prng = std.Random.DefaultPrng.init(1);
    var expected: u64 = 100;
    var reached = false;
    for (0..40) |_| {
        const wait = b.next(prng.random());
        // next() returns a wait in [0, ceiling] and doubles the ceiling after.
        try std.testing.expect(wait <= expected);
        expected = @min(expected * 2, 30_000);
        try std.testing.expectEqual(expected, b.ceiling_ms);
        reached = reached or b.ceiling_ms == 30_000;
    }
    try std.testing.expect(reached);
    try std.testing.expectEqual(@as(u64, 30_000), halted_max_backoff_ms);
}
