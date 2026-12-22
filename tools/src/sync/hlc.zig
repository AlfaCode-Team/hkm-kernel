//! Hybrid Logical Clocks — the ordering spine of the sync engine.
//!
//! WHY NOT WALL TIME
//! -----------------
//! Device sync has to decide which of two concurrent writes wins, and the
//! obvious answer — "the later wall-clock timestamp" — is wrong on a fleet of
//! phones. A device whose clock is eleven minutes fast wins every conflict it
//! takes part in, for as long as the drift lasts, and a device whose clock is
//! behind can never overwrite anything. Worse, the loser's value is simply
//! gone: nothing in the data says a merge happened.
//!
//! An HLC is a wall-clock reading that is never allowed to go backwards, with a
//! logical counter to break ties within the same millisecond. It keeps two
//! properties we need at once:
//!
//!   * causality — if op B was created on a device that had already SEEN op A,
//!     then B.hlc > A.hlc, always, whatever the device clocks say;
//!   * readability — the wall half is still a real timestamp, so an operator
//!     reading the log sees when something happened, which a Lamport counter
//!     alone cannot tell them.
//!
//! WHY THE DRIFT CEILING
//! ---------------------
//! HLC adopts the maximum of what it has seen, which is exactly the hole an
//! attacker (or a broken NTP client) walks through: one op stamped with the
//! year 3000 drags every replica's clock forward and wins every conflict
//! thereafter, permanently. `Clock.observe` therefore REFUSES a remote reading
//! more than `max_drift_ms` ahead of local wall time rather than adopting it.
//! Firestore sidesteps this by stamping writes server-side and discarding the
//! client's opinion; we keep the client's timestamp (it is what makes offline
//! writes order correctly against each other) and bound it instead.

const std = @import("std");

/// Default ceiling on how far ahead of us a remote clock may claim to be.
/// Five minutes is the usual Kerberos-style allowance: wide enough for an
/// un-synced phone, far too narrow to park a value at the top of the order.
pub const default_max_drift_ms: u64 = 5 * 60 * 1000;

/// Ceiling on a hybrid timestamp's logical counter.
///
/// The counter advances only when two stamps land in the SAME millisecond, so
/// a real replica's counter stays in the low thousands; reaching 16.7 million
/// would mean sixteen million writes inside one millisecond. A remote reading
/// above this is not a fast device, it is a crafted one — and `counter + 1` on
/// a u32 already at its maximum is an integer overflow, which in a safe build
/// is a panic that takes the whole server down with it. Bounding the value on
/// the way in is what makes the arithmetic in `observe` unable to overflow at
/// all; the saturating adds below are the second belt.
pub const max_counter: u32 = 1 << 24;

/// A hybrid logical timestamp. Compared as (wall, counter); the device id is
/// the third component and lives in `op.zig`, because an HLC on its own is not
/// a total order and pretending otherwise invites a coin-flip merge.
pub const Hlc = struct {
    /// Milliseconds since the Unix epoch, monotonic per replica.
    wall: u64 = 0,
    /// Ticks within one millisecond, or past a stalled/backwards wall clock.
    counter: u32 = 0,

    pub const zero: Hlc = .{ .wall = 0, .counter = 0 };

    pub fn order(a: Hlc, b: Hlc) std.math.Order {
        if (a.wall != b.wall) return if (a.wall < b.wall) .lt else .gt;
        if (a.counter != b.counter) return if (a.counter < b.counter) .lt else .gt;
        return .eq;
    }

    pub fn lessThan(a: Hlc, b: Hlc) bool {
        return a.order(b) == .lt;
    }

    pub fn eql(a: Hlc, b: Hlc) bool {
        return a.wall == b.wall and a.counter == b.counter;
    }

    pub fn max(a: Hlc, b: Hlc) Hlc {
        return if (a.order(b) == .lt) b else a;
    }

    /// `1764950400000.3` — sortable as text as well as numerically, which is
    /// what makes `hkm sync log` greppable.
    pub fn format(self: Hlc, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}.{d}", .{ self.wall, self.counter });
    }
};

pub const ObserveError = error{
    /// The remote reading is further ahead of us than the drift ceiling allows.
    /// Not retryable by the sender: it has to fix its clock.
    ClockDriftTooLarge,
    /// The remote reading's logical counter is above `max_counter`. No real
    /// replica produces one; a crafted one used to crash this process.
    ClockCounterTooLarge,
};

/// One replica's clock. Not thread-safe on purpose — the store owns exactly one
/// and holds its lock around every tick, so a second lock here would be a
/// second place to get the ordering wrong.
pub const Clock = struct {
    last: Hlc = .zero,
    max_drift_ms: u64 = default_max_drift_ms,

    pub fn init(max_drift_ms: u64) Clock {
        return .{ .last = .zero, .max_drift_ms = max_drift_ms };
    }

    /// Stamp a LOCAL event. `wall_ms` is passed in rather than read here so the
    /// engine stays a pure function of its inputs and the tests can drive a
    /// clock that jumps, stalls and runs backwards.
    pub fn tick(self: *Clock, wall_ms: u64) Hlc {
        if (wall_ms > self.last.wall) {
            self.last = .{ .wall = wall_ms, .counter = 0 };
        } else {
            // Covers both "same millisecond" and "the system clock went
            // backwards" (NTP step, DST-mangled RTC, a user setting the date).
            // The counter absorbs it; the stamp never regresses.
            self.last = .{ .wall = self.last.wall, .counter = self.last.counter +| 1 };
        }
        return self.last;
    }

    /// Merge a remote reading in, then stamp. The returned value is greater
    /// than both our previous stamp and `remote`, which is the guarantee the
    /// merge rules rest on.
    pub fn observe(self: *Clock, remote: Hlc, wall_ms: u64) ObserveError!Hlc {
        if (remote.wall > wall_ms and remote.wall - wall_ms > self.max_drift_ms) {
            return error.ClockDriftTooLarge;
        }
        // Bounded BEFORE it is used in any addition. `op.validate` rejects the
        // same thing on the way into the log, so this is the second of two
        // gates rather than the only one.
        if (remote.counter > max_counter) return error.ClockCounterTooLarge;

        const wall = @max(@max(wall_ms, self.last.wall), remote.wall);
        var counter: u32 = 0;
        if (wall == self.last.wall and wall == remote.wall) {
            counter = @max(self.last.counter, remote.counter) +| 1;
        } else if (wall == self.last.wall) {
            counter = self.last.counter +| 1;
        } else if (wall == remote.wall) {
            counter = remote.counter +| 1;
        }

        self.last = .{ .wall = wall, .counter = counter };
        return self.last;
    }
};

test "tick advances with the wall clock" {
    var c: Clock = .init(default_max_drift_ms);
    const a = c.tick(1000);
    const b = c.tick(1001);
    try std.testing.expect(a.lessThan(b));
    try std.testing.expectEqual(@as(u32, 0), b.counter);
}

test "tick never regresses when the wall clock does" {
    var c: Clock = .init(default_max_drift_ms);
    const a = c.tick(5000);
    const b = c.tick(4000); // clock stepped backwards by a second
    const d = c.tick(4000);
    try std.testing.expect(a.lessThan(b));
    try std.testing.expect(b.lessThan(d));
    try std.testing.expectEqual(@as(u64, 5000), d.wall);
    try std.testing.expectEqual(@as(u32, 2), d.counter);
}

test "same millisecond ticks are ordered by the counter" {
    var c: Clock = .init(default_max_drift_ms);
    const a = c.tick(7);
    const b = c.tick(7);
    try std.testing.expect(a.lessThan(b));
    try std.testing.expectEqual(@as(u32, 1), b.counter);
}

test "observe dominates both sides" {
    var c: Clock = .init(default_max_drift_ms);
    _ = c.tick(1000);
    const remote: Hlc = .{ .wall = 1000, .counter = 9 };
    const got = try c.observe(remote, 1000);
    try std.testing.expect(remote.lessThan(got));
    try std.testing.expectEqual(@as(u32, 10), got.counter);
}

test "observe carries causality forward from a faster remote" {
    var c: Clock = .init(default_max_drift_ms);
    const remote: Hlc = .{ .wall = 2000, .counter = 3 };
    // Our own wall clock is a second behind the remote's, within the ceiling.
    const got = try c.observe(remote, 1000);
    try std.testing.expectEqual(@as(u64, 2000), got.wall);
    try std.testing.expect(remote.lessThan(got));
    // And a later local tick still sits above the adopted reading.
    try std.testing.expect(got.lessThan(c.tick(1001)));
}

test "observe refuses a clock parked in the future" {
    var c: Clock = .init(default_max_drift_ms);
    const bogus: Hlc = .{ .wall = 1000 + default_max_drift_ms + 1, .counter = 0 };
    try std.testing.expectError(error.ClockDriftTooLarge, c.observe(bogus, 1000));
    // Rejected means NOT adopted: the local clock is untouched, so one bad op
    // cannot drag this replica's order forward.
    try std.testing.expectEqual(Hlc.zero, c.last);
}

test "observe refuses a counter no real replica could produce" {
    var c: Clock = .init(default_max_drift_ms);
    _ = c.tick(1000);
    // This exact value — a u32 at its maximum, with a wall inside the drift
    // ceiling — crashed the server with `panic: integer overflow` before the
    // bound existed. One crafted op per process was enough.
    const crafted: Hlc = .{ .wall = 1000, .counter = std.math.maxInt(u32) };
    try std.testing.expectError(error.ClockCounterTooLarge, c.observe(crafted, 1000));
    // Refused means not adopted.
    try std.testing.expectEqual(@as(u64, 1000), c.last.wall);
    try std.testing.expectEqual(@as(u32, 0), c.last.counter);
    // And the bound itself is still usable.
    const edge: Hlc = .{ .wall = 1000, .counter = max_counter };
    const got = try c.observe(edge, 1000);
    try std.testing.expectEqual(max_counter + 1, got.counter);
}

test "observe tolerates a remote at the edge of the ceiling" {
    var c: Clock = .init(default_max_drift_ms);
    const edge: Hlc = .{ .wall = 1000 + default_max_drift_ms, .counter = 0 };
    const got = try c.observe(edge, 1000);
    try std.testing.expectEqual(edge.wall, got.wall);
}
