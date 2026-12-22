//! The op — the only unit of change in the engine — and its binary form.
//!
//! Every write a device makes is one op, kept forever. Nothing in this engine
//! ever overwrites a stored value: state is the FOLD of the ops, so "lossless"
//! is not a promise about the merge rules but a property of the storage. Two
//! devices that edited the same document while offline both still have their
//! op in the log after they meet, whichever one the merge rules show. That is
//! the difference from Firestore and from Atlas Device Sync, where the losing
//! write is discarded on arrival and no later question about it can be
//! answered.
//!
//! THE OP ID
//! ---------
//! `(device, dev_seq)` — a replica id and that replica's own monotonic counter.
//! It is minted offline, it is stable across retries, and it is what makes the
//! protocol idempotent: a device that loses the reply to a push re-sends the
//! same ops, and the server recognises every one of them. At-least-once
//! delivery with a stable op id is exactly-once application, and it costs one
//! integer per device rather than a distributed transaction.
//!
//! WHY A FIXED 64-BYTE HEADER
//! --------------------------
//! The alternative — varints — saves a handful of bytes per op and costs the
//! ability to look at one offset and know the shape of the record. Recovery
//! after a torn write reads headers out of a half-written file; a fixed header
//! is checkable in one comparison, a varint stream has to be parsed to be
//! doubted. The log is the thing that must survive a crash, so it gets the
//! boring format.

const std = @import("std");
const hlc = @import("hlc.zig");
const ids = @import("ids.zig");
const scope_mod = @import("scope.zig");
const value_mod = @import("value.zig");

const Hlc = hlc.Hlc;
const DeviceId = ids.DeviceId;
const Value = value_mod.Value;

/// Bumped only for a change that an older reader cannot interpret. A reader
/// that meets a higher version refuses the record instead of guessing — which
/// is why the version is the FIRST byte, before any length it would have to
/// trust.
pub const format_version: u8 = 1;

pub const header_len: usize = 64;

/// Ceiling on one value's payload. A device sync log is not a blob store: big
/// media belongs behind a URL in a field, not inside an op that every replica
/// has to download to replay the log. 1 MiB is generous for a document field
/// and small enough that a malicious length cannot be used to make a replica
/// allocate its way out of memory.
pub const max_value_len: usize = 1 << 20;

pub const Kind = enum(u8) {
    /// Last-write-wins register at `path`.
    set = 1,
    /// Tombstone for `path` — the field is gone, and the tombstone has a
    /// timestamp so a later `set` can legitimately bring it back.
    del = 2,
    /// Add `value` (an int or float) to the counter at `path`. COMMUTATIVE:
    /// two offline devices that each add 1 produce 2, not 1. This is the case
    /// a naive read-modify-write `set` gets wrong, and it is why every serious
    /// sync engine grows a counter type: Atlas Device Sync shipped an
    /// increment op for it, Ditto has COUNTER, Firestore has a server-side
    /// increment transform. We match them here; the difference is elsewhere
    /// (the loser of a `set` conflict stays in the log).
    inc = 3,
    /// Add a member to the set at `path`.
    sadd = 4,
    /// Remove a member from the set at `path`.
    srem = 5,
    /// Tombstone for the whole document.
    docdel = 6,

    pub fn fromByte(b: u8) DecodeError!Kind {
        return switch (b) {
            1...6 => @enumFromInt(b),
            else => error.UnknownKind,
        };
    }

    pub fn name(self: Kind) []const u8 {
        return switch (self) {
            .set => "set",
            .del => "del",
            .inc => "inc",
            .sadd => "sadd",
            .srem => "srem",
            .docdel => "docdel",
        };
    }

    pub fn parse(text: []const u8) ?Kind {
        inline for (@typeInfo(Kind).@"enum".field_values) |v| {
            const k: Kind = @enumFromInt(v);
            if (std.mem.eql(u8, text, k.name())) return k;
        }
        return null;
    }
};

pub const DecodeError = error{
    UnknownKind,
    /// The record claims a format this build cannot read.
    UnsupportedFormatVersion,
    /// Lengths in the header do not add up to the bytes present.
    MalformedRecord,
    ValueTooLarge,
} || value_mod.DecodeError || ids.NameError;

pub const Op = struct {
    device: DeviceId,
    /// This device's own counter. `(device, dev_seq)` is the op id.
    dev_seq: u64,
    hlc: Hlc,
    kind: Kind,
    /// Sync partition — the unit of subscription and of access control.
    /// Empty means the realm's default partition.
    partition: []const u8 = "",
    collection: []const u8,
    doc: []const u8,
    /// Field path. Empty for `docdel`.
    path: []const u8 = "",
    value: Value = .null,
    /// Position in the accepting replica's log, assigned on append. Zero means
    /// "not yet in a log" — it is a LOCAL cursor, not part of the op's
    /// identity, so it is deliberately excluded from `sameOp`.
    seq: u64 = 0,

    /// Identity: two ops with the same id ARE the same op, however they
    /// arrived and however many times.
    pub fn sameOp(a: Op, b: Op) bool {
        return a.device.eql(b.device) and a.dev_seq == b.dev_seq;
    }

    /// The total merge order: HLC, then device id, then the device's own
    /// sequence.
    ///
    /// The device id tiebreak is what makes the result the SAME on every
    /// replica. Two devices can legitimately produce the identical HLC (same
    /// millisecond, same counter, no causal link between them); if the order
    /// were decided by arrival time, two phones would disagree about the
    /// winner and stay disagreeing — the failure that looks like "my edit came
    /// back" days later.
    pub fn mergeOrder(a: Op, b: Op) std.math.Order {
        switch (a.hlc.order(b.hlc)) {
            .lt => return .lt,
            .gt => return .gt,
            .eq => {},
        }
        switch (a.device.order(b.device)) {
            .lt => return .lt,
            .gt => return .gt,
            .eq => {},
        }
        if (a.dev_seq == b.dev_seq) return .eq;
        return if (a.dev_seq < b.dev_seq) .lt else .gt;
    }

    pub fn dominates(a: Op, b: Op) bool {
        return a.mergeOrder(b) == .gt;
    }

    /// Validate everything the engine will later assume. Called on the way IN,
    /// once, before the op can reach the log.
    pub fn validate(self: Op) ValidateError!void {
        // The log is permanent, so a timestamp the merge arithmetic cannot
        // handle must never reach it — not even on a path that skips the
        // clock. See `hlc.max_counter`.
        if (self.hlc.counter > hlc.max_counter) return error.ClockCounterTooLarge;
        try ids.validateName(self.collection);
        try ids.validateName(self.doc);
        // The partition is a SCOPE PATH — `group.project.room` — so it gets
        // the scope grammar rather than the plain name grammar. The difference
        // is the separator: `a..b` and `a.` pass `validateName` and would
        // become a scope with a segment no device can name and no prefix can
        // reach.
        try scope_mod.validate(self.partition);
        try ids.validatePath(self.path);
        if (self.value.encodedLen() > max_value_len) return error.ValueTooLarge;

        switch (self.kind) {
            // A field op with no field would be a whole-document write under
            // another name, and the merge rules for the two differ.
            .set, .del, .inc, .sadd, .srem => if (self.path.len == 0) return error.PathRequired,
            // ...and a document tombstone with a field path would look like a
            // field delete to a reader skimming the log.
            .docdel => if (self.path.len != 0) return error.PathNotAllowed,
        }

        switch (self.kind) {
            // A counter delta has to be a number, or the fold has nothing to
            // add. Caught here rather than at merge time: the log is permanent,
            // and an un-addable delta would fail on every replay forever.
            .inc => switch (self.value) {
                .int, .float => {},
                else => return error.CounterDeltaNotNumeric,
            },
            // A set member is a key, so it has to be comparable byte-for-byte.
            // Floats are excluded on purpose: two devices that compute 0.1+0.2
            // differently would hold "the same" member twice.
            .sadd, .srem => switch (self.value) {
                .string, .int, .bytes => {},
                else => return error.SetMemberNotKeyable,
            },
            .del, .docdel => switch (self.value) {
                .null => {},
                // A tombstone carrying a value is a contradiction; accepting
                // one would leave a reader to guess which half was meant.
                else => return error.TombstoneCarriesValue,
            },
            .set => {},
        }
    }

    pub fn dupe(self: Op, allocator: std.mem.Allocator) !Op {
        var out = self;
        out.partition = try allocator.dupe(u8, self.partition);
        out.collection = try allocator.dupe(u8, self.collection);
        out.doc = try allocator.dupe(u8, self.doc);
        out.path = try allocator.dupe(u8, self.path);
        out.value = try self.value.dupe(allocator);
        return out;
    }

    pub fn encodedLen(self: Op) usize {
        return header_len + self.partition.len + self.collection.len +
            self.doc.len + self.path.len + self.value.encodedLen();
    }

    pub fn encodeInto(self: Op, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        var h: [header_len]u8 = @splat(0);
        h[0] = format_version;
        h[1] = @intFromEnum(self.kind);
        h[2] = @intFromEnum(self.value.tag());
        h[3] = 0; // flags — reserved, must stay zero so a future reader can use it
        std.mem.writeInt(u32, h[4..8], @intCast(self.partition.len), .little);
        std.mem.writeInt(u32, h[8..12], @intCast(self.collection.len), .little);
        std.mem.writeInt(u32, h[12..16], @intCast(self.doc.len), .little);
        std.mem.writeInt(u32, h[16..20], @intCast(self.path.len), .little);
        std.mem.writeInt(u32, h[20..24], @intCast(self.value.encodedLen()), .little);
        std.mem.writeInt(u64, h[24..32], self.device.raw, .little);
        std.mem.writeInt(u64, h[32..40], self.dev_seq, .little);
        std.mem.writeInt(u64, h[40..48], self.hlc.wall, .little);
        std.mem.writeInt(u32, h[48..52], self.hlc.counter, .little);
        std.mem.writeInt(u32, h[52..56], 0, .little);
        std.mem.writeInt(u64, h[56..64], self.seq, .little);

        try out.appendSlice(allocator, &h);
        try out.appendSlice(allocator, self.partition);
        try out.appendSlice(allocator, self.collection);
        try out.appendSlice(allocator, self.doc);
        try out.appendSlice(allocator, self.path);
        try self.value.encodeInto(allocator, out);
    }

    /// Decode one op. The returned strings BORROW `buf`, so the log reader can
    /// walk a buffer without an allocation per record. Callers that keep an op
    /// past the buffer's life call `dupe`.
    pub fn decode(buf: []const u8) DecodeError!Op {
        if (buf.len < header_len) return error.MalformedRecord;
        if (buf[0] != format_version) return error.UnsupportedFormatVersion;

        const kind = try Kind.fromByte(buf[1]);
        const tag = try value_mod.Tag.fromByte(buf[2]);
        if (buf[3] != 0) return error.UnsupportedFormatVersion;

        const partition_len = std.mem.readInt(u32, buf[4..8], .little);
        const collection_len = std.mem.readInt(u32, buf[8..12], .little);
        const doc_len = std.mem.readInt(u32, buf[12..16], .little);
        const path_len = std.mem.readInt(u32, buf[16..20], .little);
        const value_len = std.mem.readInt(u32, buf[20..24], .little);

        if (value_len > max_value_len) return error.ValueTooLarge;

        // Summed as u64 so a crafted header cannot wrap the total back into
        // range and make a short buffer look long enough.
        const total: u64 = @as(u64, header_len) + partition_len + collection_len +
            doc_len + path_len + value_len;
        if (total != buf.len) return error.MalformedRecord;

        var at: usize = header_len;
        const partition = buf[at..][0..partition_len];
        at += partition_len;
        const collection = buf[at..][0..collection_len];
        at += collection_len;
        const doc = buf[at..][0..doc_len];
        at += doc_len;
        const path = buf[at..][0..path_len];
        at += path_len;
        const payload = buf[at..][0..value_len];

        return .{
            .device = .{ .raw = std.mem.readInt(u64, buf[24..32], .little) },
            .dev_seq = std.mem.readInt(u64, buf[32..40], .little),
            .hlc = .{
                .wall = std.mem.readInt(u64, buf[40..48], .little),
                .counter = std.mem.readInt(u32, buf[48..52], .little),
            },
            .kind = kind,
            .partition = partition,
            .collection = collection,
            .doc = doc,
            .path = path,
            .value = try Value.decode(tag, payload),
            .seq = std.mem.readInt(u64, buf[56..64], .little),
        };
    }
};

pub const ValidateError = error{
    ClockCounterTooLarge,
    PathRequired,
    PathNotAllowed,
    CounterDeltaNotNumeric,
    SetMemberNotKeyable,
    TombstoneCarriesValue,
    ValueTooLarge,
} || ids.NameError || scope_mod.Error;

fn sampleOp() Op {
    return .{
        .device = .{ .raw = 0xabcdef0123456789 },
        .dev_seq = 7,
        .hlc = .{ .wall = 1764950400000, .counter = 3 },
        .kind = .set,
        .partition = "tenant:42",
        .collection = "patients",
        .doc = "p-001",
        .path = "vitals.bp.systolic",
        .value = .{ .int = 128 },
        .seq = 91,
    };
}

test "an op round-trips through its binary form" {
    const a = std.testing.allocator;
    const op = sampleOp();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try op.encodeInto(a, &buf);
    try std.testing.expectEqual(op.encodedLen(), buf.items.len);

    const back = try Op.decode(buf.items);
    try std.testing.expect(op.sameOp(back));
    try std.testing.expectEqual(op.kind, back.kind);
    try std.testing.expectEqual(op.seq, back.seq);
    try std.testing.expect(op.hlc.eql(back.hlc));
    try std.testing.expectEqualStrings(op.partition, back.partition);
    try std.testing.expectEqualStrings(op.collection, back.collection);
    try std.testing.expectEqualStrings(op.doc, back.doc);
    try std.testing.expectEqualStrings(op.path, back.path);
    try std.testing.expect(op.value.eql(back.value));
}

test "decode refuses a truncated record" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try sampleOp().encodeInto(a, &buf);
    try std.testing.expectError(error.MalformedRecord, Op.decode(buf.items[0 .. buf.items.len - 1]));
    try std.testing.expectError(error.MalformedRecord, Op.decode(buf.items[0..10]));
}

test "decode refuses a length that does not match the bytes" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try sampleOp().encodeInto(a, &buf);
    // Claim a 4 GiB document id; the total must not wrap back into range.
    std.mem.writeInt(u32, buf.items[12..16], 0xffffffff, .little);
    try std.testing.expectError(error.MalformedRecord, Op.decode(buf.items));
}

test "decode refuses a newer format and an unknown kind" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try sampleOp().encodeInto(a, &buf);

    const saved = buf.items[0];
    buf.items[0] = format_version + 1;
    try std.testing.expectError(error.UnsupportedFormatVersion, Op.decode(buf.items));
    buf.items[0] = saved;

    buf.items[1] = 42;
    try std.testing.expectError(error.UnknownKind, Op.decode(buf.items));
}

test "merge order is total and agrees on both replicas" {
    var a = sampleOp();
    var b = sampleOp();
    b.device = .{ .raw = a.device.raw + 1 };
    // Same HLC, different device: the id decides, and it decides the same way
    // whichever replica asks.
    try std.testing.expectEqual(std.math.Order.lt, a.mergeOrder(b));
    try std.testing.expectEqual(std.math.Order.gt, b.mergeOrder(a));

    b.hlc = .{ .wall = a.hlc.wall + 1, .counter = 0 };
    try std.testing.expect(b.dominates(a));

    // Identity ignores the local log position.
    var c = sampleOp();
    c.seq = 10_000;
    try std.testing.expect(a.sameOp(c));
    try std.testing.expectEqual(std.math.Order.eq, a.mergeOrder(c));
}

test "validate refuses an unusable logical counter" {
    var op = sampleOp();
    op.hlc.counter = std.math.maxInt(u32);
    try std.testing.expectError(error.ClockCounterTooLarge, op.validate());
    op.hlc.counter = hlc.max_counter;
    try op.validate();
}

test "validate enforces the shape of each kind" {
    var op = sampleOp();
    try op.validate();

    op.path = "";
    try std.testing.expectError(error.PathRequired, op.validate());

    op = sampleOp();
    op.kind = .docdel;
    op.value = .null;
    try std.testing.expectError(error.PathNotAllowed, op.validate());
    op.path = "";
    try op.validate();

    op = sampleOp();
    op.kind = .inc;
    op.value = .{ .string = "1" };
    try std.testing.expectError(error.CounterDeltaNotNumeric, op.validate());
    op.value = .{ .int = 1 };
    try op.validate();

    op = sampleOp();
    op.kind = .sadd;
    op.value = .{ .float = 0.3 };
    try std.testing.expectError(error.SetMemberNotKeyable, op.validate());

    op = sampleOp();
    op.kind = .del;
    op.value = .{ .int = 1 };
    try std.testing.expectError(error.TombstoneCarriesValue, op.validate());

    op = sampleOp();
    op.collection = "bad name";
    try std.testing.expectError(error.InvalidNameChar, op.validate());
}

test "kind names parse back" {
    inline for (@typeInfo(Kind).@"enum".field_values) |v| {
        const k: Kind = @enumFromInt(v);
        try std.testing.expectEqual(k, Kind.parse(k.name()).?);
    }
    try std.testing.expectEqual(@as(?Kind, null), Kind.parse("nope"));
}
