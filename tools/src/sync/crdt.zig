//! The merge: how a pile of ops becomes one document, identically on every
//! replica.
//!
//! THE SHAPE OF THE RULE
//! ---------------------
//! Ops are folded in the TOTAL merge order from `op.zig` — HLC, then device id,
//! then that device's sequence. Because the order is total and derived only
//! from the ops themselves, every replica folds the same pile into the same
//! document; nothing depends on arrival order, on who connected first, or on a
//! server being present at all. Two phones that have never met the same server
//! agree the moment they have the same ops.
//!
//! Folding in order (rather than keeping per-field CRDT metadata and applying
//! ops as they land) is a deliberate trade: it costs a sort per materialisation
//! and buys rules a reader can check by hand. Snapshots bound what has to be
//! re-folded; see `store.zig`.
//!
//! WHAT EACH KIND MEANS, AND WHY
//! -----------------------------
//!   set    a last-write-wins register at that field. The LOSING value is still
//!          in the log — that is what "lossless" buys: the merge picks one, the
//!          history keeps both, and `hkm sync log` can show who lost.
//!   del    removes the field. A later `set` legitimately brings it back, which
//!          is why the tombstone is ordered rather than absolute.
//!   inc    a delta applied ON TOP of whatever register value precedes it. Two
//!          devices offline, each +1, gives +2 — the increment is never
//!          "overwritten", because it is not a value, it is an addition. This
//!          is the case Firestore's offline queue and Realm's LWW counters both
//!          lose, and it is usually money or a tally when they do.
//!   sadd   adds a member, `srem` removes it. The newer op wins, and "newer"
//!   srem   is the SAME total order the rest of the merge uses: HLC wall, then
//!          counter, then device id, then dev_seq. There is no add-bias. An add
//!          and a remove of one member bearing the identical HLC are separated
//!          by device id, so the winner is arbitrary but every replica picks
//!          the same one — which is what convergence requires. If an
//!          application needs add to win such a tie, it must say so in its own
//!          data (a `removed_at` field, say), not rely on the merge.
//!   docdel removes the document — every field below the tombstone's stamp.
//!          Writing any field afterwards resurrects the document with exactly
//!          the fields written after the tombstone, which is what a device
//!          editing a record it had not yet learned was deleted should produce.
//!
//! A field's TYPE is decided by its newest op: `sadd` on a register turns the
//! field into a set, `set` on a set replaces it with a register. The previous
//! shape is not merged in — a set and a scalar have no meaningful union — but
//! it remains in the log.

const std = @import("std");
const op_mod = @import("op.zig");
const value_mod = @import("value.zig");

const Op = op_mod.Op;
const Value = value_mod.Value;

/// A counter's running total. Integers stay integers until a float delta
/// arrives, so a tally of whole things never acquires a decimal point and the
/// rounding error that comes with it.
pub const Number = union(enum) {
    int: i64,
    float: f64,

    pub fn fromValue(v: Value) ?Number {
        return switch (v) {
            .int => |i| .{ .int = i },
            .float => |f| .{ .float = f },
            else => null,
        };
    }

    pub fn add(self: Number, other: Number) Number {
        if (self == .int and other == .int) {
            // Saturating, not wrapping: a counter that has been incremented
            // past i64 is a bug upstream, and wrapping to a huge negative
            // number turns it into a silently wrong balance.
            return .{ .int = std.math.add(i64, self.int, other.int) catch
                if (other.int > 0) std.math.maxInt(i64) else std.math.minInt(i64) };
        }
        return .{ .float = self.asFloat() + other.asFloat() };
    }

    pub fn asFloat(self: Number) f64 {
        return switch (self) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
        };
    }

    pub fn toValue(self: Number) Value {
        return switch (self) {
            .int => |i| .{ .int = i },
            .float => |f| .{ .float = f },
        };
    }
};

/// One field of a document, in whichever shape its newest op gave it.
pub const Field = union(enum) {
    register: Value,
    counter: Number,
    /// Member key → member value. The key is the member's binary encoding
    /// (tag byte + payload) so that the integer 1 and the string "1" are two
    /// members, not one; the value is kept so the member can be rendered with
    /// its original type.
    members: std.StringArrayHashMapUnmanaged(Value),
};

/// A materialised document. Backed by an ARENA: `fold` duplicates every key and
/// value into it and nothing is freed individually, because the whole state is
/// discarded together at the end of the request that asked for it.
pub const DocState = struct {
    arena: std.mem.Allocator,
    /// False once any op has written a field that outlives the last tombstone.
    deleted: bool = true,
    /// Path → field. Insertion-ordered; `sortedPaths` gives a stable view.
    fields: std.StringArrayHashMapUnmanaged(Field) = .empty,

    pub fn init(arena: std.mem.Allocator) DocState {
        return .{ .arena = arena };
    }

    pub fn exists(self: *const DocState) bool {
        return !self.deleted and self.fields.count() > 0;
    }

    pub fn get(self: *const DocState, path: []const u8) ?Field {
        return self.fields.get(path);
    }

    /// Apply one op. MUST be called in merge order — `fold` is the entry point
    /// that guarantees it. Calling this directly with unordered ops produces a
    /// document that depends on call order, which is the bug this engine
    /// exists to avoid.
    pub fn applyInOrder(self: *DocState, o: Op) !void {
        switch (o.kind) {
            .docdel => {
                // Drop everything below the tombstone. Anything above it comes
                // later in the fold and re-creates the document.
                self.fields.clearRetainingCapacity();
                self.deleted = true;
                return;
            },
            .del => {
                _ = self.fields.orderedRemove(o.path);
                return;
            },
            .set => {
                try self.put(o.path, .{ .register = try o.value.dupe(self.arena) });
                self.deleted = false;
                return;
            },
            .inc => {
                const delta = Number.fromValue(o.value) orelse return; // validate() already refused these
                const base: Number = blk: {
                    const existing = self.fields.get(o.path) orelse break :blk .{ .int = 0 };
                    break :blk switch (existing) {
                        .counter => |c| c,
                        // A register that holds a number is the counter's base:
                        // `set 10` then `inc 1` is 11, not 1.
                        .register => |v| Number.fromValue(v) orelse .{ .int = 0 },
                        // Incrementing a set has no arithmetic meaning; the
                        // field becomes a counter starting from zero and the
                        // members stay in the log.
                        .members => .{ .int = 0 },
                    };
                };
                try self.put(o.path, .{ .counter = base.add(delta) });
                self.deleted = false;
                return;
            },
            .sadd => {
                const existing = self.fields.get(o.path);
                var members: std.StringArrayHashMapUnmanaged(Value) = switch (existing orelse Field{ .members = .empty }) {
                    .members => |m| m,
                    else => .empty,
                };
                const key = try memberKey(self.arena, o.value);
                try members.put(self.arena, key, try o.value.dupe(self.arena));
                try self.put(o.path, .{ .members = members });
                self.deleted = false;
                return;
            },
            .srem => {
                const existing = self.fields.get(o.path) orelse return;
                switch (existing) {
                    .members => |m| {
                        var members = m;
                        const key = try memberKey(self.arena, o.value);
                        _ = members.orderedRemove(key);
                        try self.put(o.path, .{ .members = members });
                        // Removing the last member leaves an EMPTY set, not a
                        // missing field: "this list is empty" and "this record
                        // has no list" are different answers, and a device that
                        // cleared a list deliberately should see it stay clear.
                        self.deleted = false;
                    },
                    else => {},
                }
                return;
            },
        }
    }

    fn put(self: *DocState, path: []const u8, f: Field) !void {
        if (self.fields.getKey(path) == null) {
            try self.fields.put(self.arena, try self.arena.dupe(u8, path), f);
        } else {
            try self.fields.put(self.arena, path, f);
        }
    }

    /// Field paths in byte order — the order the JSON view uses, so two
    /// replicas rendering the same document produce byte-identical output.
    pub fn sortedPaths(self: *const DocState, allocator: std.mem.Allocator) ![][]const u8 {
        const out = try allocator.alloc([]const u8, self.fields.count());
        for (self.fields.keys(), 0..) |k, i| out[i] = k;
        std.mem.sort([]const u8, out, {}, lessThanPath);
        return out;
    }
};

/// Order two dotted paths SEGMENT BY SEGMENT, not byte by byte.
///
/// `renderLevel` groups the paths sharing a segment by walking a contiguous
/// run, which is only correct if a plain byte sort puts them together — and it
/// does not. `.` is 0x2E, so any separator-free key whose bytes fall between
/// the shared prefix and `.` sorts BETWEEN them and splits the run: with
/// `a`, `a-x` and `a.b` (`-` is 0x2D), a byte sort gives `a`, `a-x`, `a.b`,
/// the run for segment `a` breaks in two, and the renderer emits the key `a`
/// TWICE — `{"a":1,"a-x":2,"a":{"b":3}}`. Zig's own JSON parser rejects that
/// outright as `DuplicateField`, so the engine could render a document that
/// strict clients could not read. Found by the JavaScript SDK's differential
/// tests and reproduced here before this was changed.
///
/// Comparing segment-wise fixes it at the source instead of papering over it
/// in the renderer: paths sharing a prefix become contiguous by construction,
/// so the grouping comment below becomes true. A path that is a strict prefix
/// of another sorts first, which is also what puts the shadowed leaf at the
/// head of its own run where `renderLevel` expects it.
/// Plain byte order, for set MEMBER keys — which are binary payloads, not
/// dotted paths, and must not be split on `.`.
fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    var ia: usize = 0;
    var ib: usize = 0;
    while (ia < a.len and ib < b.len) {
        const ea = std.mem.indexOfScalarPos(u8, a, ia, '.') orelse a.len;
        const eb = std.mem.indexOfScalarPos(u8, b, ib, '.') orelse b.len;
        switch (std.mem.order(u8, a[ia..ea], b[ib..eb])) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        ia = ea + 1;
        ib = eb + 1;
    }
    // One ran out of segments: the shorter path is the prefix, and sorts first.
    return a.len - @min(a.len, ia) < b.len - @min(b.len, ib);
}

/// The identity of a set member: its tag byte followed by its binary payload.
fn memberKey(allocator: std.mem.Allocator, v: Value) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.append(allocator, @intFromEnum(v.tag()));
    try v.encodeInto(allocator, &buf);
    return buf.toOwnedSlice(allocator);
}

/// Fold ops into a document. `ops` may be in any order and may contain ops for
/// other documents — they are ignored, so a caller can hand over a whole
/// collection's slice without filtering it first.
///
/// `arena` holds the result; `scratch` holds the sort buffer and can be the
/// same allocator.
pub fn fold(
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    ops: []const Op,
    partition: []const u8,
    collection: []const u8,
    doc: []const u8,
) !DocState {
    var mine: std.ArrayList(Op) = .empty;
    defer mine.deinit(scratch);
    for (ops) |o| {
        // A document is identified by all THREE of these. Leaving the
        // partition out folded two tenants' writes into one state and made
        // whichever of them wrote last the answer for both.
        if (!std.mem.eql(u8, o.partition, partition)) continue;
        if (!std.mem.eql(u8, o.collection, collection)) continue;
        if (!std.mem.eql(u8, o.doc, doc)) continue;
        try mine.append(scratch, o);
    }

    std.mem.sort(Op, mine.items, {}, struct {
        fn lt(_: void, a: Op, b: Op) bool {
            return a.mergeOrder(b) == .lt;
        }
    }.lt);

    var state: DocState = .init(arena);
    for (mine.items) |o| try state.applyInOrder(o);
    return state;
}

/// Render a document as nested JSON, splitting field paths on '.'.
///
/// PREFIX COLLISIONS. A document can hold both `a` (a scalar) and `a.b`, and
/// JSON cannot show both under one key. The deeper path wins and the scalar is
/// omitted FROM THE VIEW — never from the log, where `hkm sync log` still shows
/// it. Dropping the object instead would hide an unbounded amount of data to
/// preserve one leaf, and silently merging them would invent a shape no device
/// wrote.
pub fn renderJson(
    allocator: std.mem.Allocator,
    state: *const DocState,
    out: *std.ArrayList(u8),
) !void {
    const paths = try state.sortedPaths(allocator);
    defer allocator.free(paths);
    try renderLevel(allocator, state, out, paths, 0);
}

fn renderLevel(
    allocator: std.mem.Allocator,
    state: *const DocState,
    out: *std.ArrayList(u8),
    paths: [][]const u8,
    depth: usize,
) !void {
    try out.append(allocator, '{');
    var i: usize = 0;
    var first = true;
    while (i < paths.len) {
        const seg = segment(paths[i], depth);
        // The run of paths sharing this segment at this depth. Sorted input
        // makes the run contiguous, so grouping needs no extra structure.
        var j = i;
        var has_leaf = false;
        var leaf_at: usize = 0;
        while (j < paths.len and std.mem.eql(u8, segment(paths[j], depth), seg)) {
            if (segmentCount(paths[j]) == depth + 1) {
                has_leaf = true;
                leaf_at = j;
            }
            j += 1;
        }
        const children = (j - i) - @as(usize, if (has_leaf) 1 else 0);

        if (!first) try out.append(allocator, ',');
        first = false;
        try value_mod.appendJsonString(allocator, out, seg);
        try out.append(allocator, ':');

        if (children == 0) {
            try renderField(allocator, out, state.fields.get(paths[leaf_at]).?);
        } else {
            // Deeper paths present: recurse over them, skipping the shadowed
            // leaf if there is one.
            var kids: std.ArrayList([]const u8) = .empty;
            defer kids.deinit(allocator);
            for (paths[i..j]) |p| {
                if (segmentCount(p) == depth + 1) continue;
                try kids.append(allocator, p);
            }
            try renderLevel(allocator, state, out, kids.items, depth + 1);
        }
        i = j;
    }
    try out.append(allocator, '}');
}

fn renderField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), f: Field) !void {
    switch (f) {
        .register => |v| try v.appendJson(allocator, out),
        .counter => |c| try c.toValue().appendJson(allocator, out),
        .members => |m| {
            // Sorted by member KEY, so the array is in the same order on every
            // replica. A set has no order of its own; inventing a stable one is
            // what keeps two renderings comparable byte-for-byte.
            const keys = try allocator.dupe([]const u8, m.keys());
            defer allocator.free(keys);
            std.mem.sort([]const u8, keys, {}, lessThanString);

            try out.append(allocator, '[');
            for (keys, 0..) |k, i| {
                if (i != 0) try out.append(allocator, ',');
                try m.get(k).?.appendJson(allocator, out);
            }
            try out.append(allocator, ']');
        },
    }
}

fn segment(path: []const u8, depth: usize) []const u8 {
    var it = std.mem.splitScalar(u8, path, '.');
    var n: usize = 0;
    while (it.next()) |s| {
        if (n == depth) return s;
        n += 1;
    }
    return path;
}

fn segmentCount(path: []const u8) usize {
    if (path.len == 0) return 0;
    return std.mem.count(u8, path, ".") + 1;
}

// ───────────────────────────── tests ─────────────────────────────
//
// Each test states a scenario two devices can actually be in, and the second
// half of most of them re-folds the SAME ops in the reverse order: a merge rule
// that depends on fold order is the defect this engine is built to prevent, so
// every rule is checked for commutativity, not just for its answer.

const ids = @import("ids.zig");

const TestOp = struct {
    kind: op_mod.Kind,
    wall: u64,
    counter: u32 = 0,
    device: u64 = 1,
    dev_seq: u64 = 1,
    path: []const u8 = "",
    value: Value = .null,

    fn op(self: TestOp) Op {
        return .{
            .device = .{ .raw = self.device },
            .dev_seq = self.dev_seq,
            .hlc = .{ .wall = self.wall, .counter = self.counter },
            .kind = self.kind,
            .collection = "patients",
            .doc = "p1",
            .path = self.path,
            .value = self.value,
        };
    }
};

fn build(comptime specs: []const TestOp) [specs.len]Op {
    var out: [specs.len]Op = undefined;
    for (specs, 0..) |s, i| out[i] = s.op();
    return out;
}

fn renderOf(allocator: std.mem.Allocator, ops: []const Op) ![]const u8 {
    var state = try fold(allocator, allocator, ops, "", "patients", "p1");
    var out: std.ArrayList(u8) = .empty;
    try renderJson(allocator, &state, &out);
    return out.toOwnedSlice(allocator);
}

/// Fold forwards and backwards and assert both give `expected` — the
/// commutativity check.
fn expectBothWays(expected: []const u8, ops: []Op) !void {
    var arena_fwd = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_fwd.deinit();
    try std.testing.expectEqualStrings(expected, try renderOf(arena_fwd.allocator(), ops));

    std.mem.reverse(Op, ops);
    var arena_rev = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_rev.deinit();
    try std.testing.expectEqualStrings(expected, try renderOf(arena_rev.allocator(), ops));
}

test "last write wins on a register, and the order it won in is total" {
    var ops = build(&.{
        .{ .kind = .set, .wall = 100, .device = 1, .path = "name", .value = .{ .string = "Ada" } },
        .{ .kind = .set, .wall = 200, .device = 2, .path = "name", .value = .{ .string = "Grace" } },
    });
    try expectBothWays("{\"name\":\"Grace\"}", &ops);
}

test "a tie on the HLC is broken by the device id, not by arrival" {
    var ops = build(&.{
        .{ .kind = .set, .wall = 100, .device = 7, .path = "name", .value = .{ .string = "seven" } },
        .{ .kind = .set, .wall = 100, .device = 9, .path = "name", .value = .{ .string = "nine" } },
    });
    try expectBothWays("{\"name\":\"nine\"}", &ops);
}

test "two offline increments both survive" {
    // The Firestore/Realm failure case: each device was offline, each added 1.
    var ops = build(&.{
        .{ .kind = .set, .wall = 100, .path = "votes", .value = .{ .int = 10 } },
        .{ .kind = .inc, .wall = 200, .device = 2, .dev_seq = 1, .path = "votes", .value = .{ .int = 1 } },
        .{ .kind = .inc, .wall = 200, .device = 3, .dev_seq = 1, .path = "votes", .value = .{ .int = 1 } },
    });
    try expectBothWays("{\"votes\":12}", &ops);
}

test "a set after increments resets the counter's base" {
    var ops = build(&.{
        .{ .kind = .inc, .wall = 100, .path = "votes", .value = .{ .int = 5 } },
        .{ .kind = .set, .wall = 300, .device = 2, .path = "votes", .value = .{ .int = 0 } },
        .{ .kind = .inc, .wall = 400, .device = 3, .path = "votes", .value = .{ .int = 2 } },
    });
    try expectBothWays("{\"votes\":2}", &ops);
}

test "an integer counter stays an integer; one float makes it a float" {
    var ops = build(&.{
        .{ .kind = .inc, .wall = 100, .path = "n", .value = .{ .int = 2 } },
        .{ .kind = .inc, .wall = 200, .device = 2, .path = "n", .value = .{ .int = 3 } },
    });
    try expectBothWays("{\"n\":5}", &ops);

    var mixed = build(&.{
        .{ .kind = .inc, .wall = 100, .path = "n", .value = .{ .int = 2 } },
        .{ .kind = .inc, .wall = 200, .device = 2, .path = "n", .value = .{ .float = 0.5 } },
    });
    try expectBothWays("{\"n\":2.5}", &mixed);
}

test "a counter overflow saturates rather than wrapping to a negative" {
    var ops = build(&.{
        .{ .kind = .set, .wall = 100, .path = "n", .value = .{ .int = std.math.maxInt(i64) } },
        .{ .kind = .inc, .wall = 200, .device = 2, .path = "n", .value = .{ .int = 5 } },
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = try renderOf(arena.allocator(), &ops);
    try std.testing.expectEqualStrings("{\"n\":9223372036854775807}", got);
}

test "set members merge, and an exact add/remove tie is broken by device id" {
    var ops = build(&.{
        .{ .kind = .sadd, .wall = 100, .device = 1, .path = "tags", .value = .{ .string = "a" } },
        .{ .kind = .sadd, .wall = 100, .device = 2, .path = "tags", .value = .{ .string = "b" } },
        // Same HLC as the add of "b", LOWER device id — so it folds first and the
        // add that follows wins. Not because adds are favoured: because device 2
        // sorts after device 1. The mirror test below is the same three ops with
        // the two device ids swapped, and there the remove wins.
        .{ .kind = .srem, .wall = 100, .device = 1, .dev_seq = 2, .path = "tags", .value = .{ .string = "b" } },
    });
    try expectBothWays("{\"tags\":[\"a\",\"b\"]}", &ops);
}

test "the same tie with the device ids swapped drops the member" {
    // The mirror of the test above: one add and one remove of "b" at the IDENTICAL
    // HLC, with the remove now on the higher device id. It wins, and "b" is gone.
    // This pair is the whole proof that the rule is a total order over device ids
    // and not an add-bias — the documentation claimed add-bias for a long time.
    var ops = build(&.{
        .{ .kind = .sadd, .wall = 100, .device = 1, .path = "tags", .value = .{ .string = "a" } },
        .{ .kind = .sadd, .wall = 100, .device = 1, .dev_seq = 2, .path = "tags", .value = .{ .string = "b" } },
        .{ .kind = .srem, .wall = 100, .device = 2, .path = "tags", .value = .{ .string = "b" } },
    });
    try expectBothWays("{\"tags\":[\"a\"]}", &ops);
}

test "a later remove does take the member out" {
    var ops = build(&.{
        .{ .kind = .sadd, .wall = 100, .path = "tags", .value = .{ .string = "a" } },
        .{ .kind = .sadd, .wall = 100, .counter = 1, .path = "tags", .value = .{ .string = "b" } },
        .{ .kind = .srem, .wall = 500, .device = 2, .path = "tags", .value = .{ .string = "b" } },
    });
    try expectBothWays("{\"tags\":[\"a\"]}", &ops);
}

test "members of different types are different members" {
    var ops = build(&.{
        .{ .kind = .sadd, .wall = 100, .path = "t", .value = .{ .int = 1 } },
        .{ .kind = .sadd, .wall = 101, .path = "t", .value = .{ .string = "1" } },
    });
    try expectBothWays("{\"t\":[1,\"1\"]}", &ops);
}

test "clearing a set leaves an empty set, not a missing field" {
    var ops = build(&.{
        .{ .kind = .sadd, .wall = 100, .path = "t", .value = .{ .string = "a" } },
        .{ .kind = .srem, .wall = 200, .path = "t", .value = .{ .string = "a" } },
    });
    try expectBothWays("{\"t\":[]}", &ops);
}

test "a field delete is undone by a later set" {
    var ops = build(&.{
        .{ .kind = .set, .wall = 100, .path = "name", .value = .{ .string = "Ada" } },
        .{ .kind = .del, .wall = 200, .device = 2, .path = "name" },
        .{ .kind = .set, .wall = 300, .device = 3, .path = "name", .value = .{ .string = "Grace" } },
    });
    try expectBothWays("{\"name\":\"Grace\"}", &ops);
}

test "a document tombstone clears what came before it" {
    var ops = build(&.{
        .{ .kind = .set, .wall = 100, .path = "name", .value = .{ .string = "Ada" } },
        .{ .kind = .set, .wall = 110, .path = "age", .value = .{ .int = 36 } },
        .{ .kind = .docdel, .wall = 200, .device = 2 },
    });
    try expectBothWays("{}", &ops);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try fold(a, a, &ops, "", "patients", "p1");
    try std.testing.expect(!state.exists());
}

test "writing after a tombstone resurrects only what was written" {
    var ops = build(&.{
        .{ .kind = .set, .wall = 100, .path = "name", .value = .{ .string = "Ada" } },
        .{ .kind = .set, .wall = 110, .path = "age", .value = .{ .int = 36 } },
        .{ .kind = .docdel, .wall = 200, .device = 2 },
        .{ .kind = .set, .wall = 300, .device = 3, .path = "name", .value = .{ .string = "Ada" } },
    });
    try expectBothWays("{\"name\":\"Ada\"}", &ops);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try fold(a, a, &ops, "", "patients", "p1");
    try std.testing.expect(state.exists());
}

test "a newer op decides the field's type" {
    var to_set = build(&.{
        .{ .kind = .set, .wall = 100, .path = "t", .value = .{ .string = "scalar" } },
        .{ .kind = .sadd, .wall = 200, .path = "t", .value = .{ .string = "a" } },
    });
    try expectBothWays("{\"t\":[\"a\"]}", &to_set);

    var to_register = build(&.{
        .{ .kind = .sadd, .wall = 100, .path = "t", .value = .{ .string = "a" } },
        .{ .kind = .set, .wall = 200, .path = "t", .value = .{ .string = "scalar" } },
    });
    try expectBothWays("{\"t\":\"scalar\"}", &to_register);
}

test "nested paths render as nested objects" {
    var ops = build(&.{
        .{ .kind = .set, .wall = 100, .path = "vitals.bp.systolic", .value = .{ .int = 128 } },
        .{ .kind = .set, .wall = 101, .path = "vitals.bp.diastolic", .value = .{ .int = 82 } },
        .{ .kind = .set, .wall = 102, .path = "vitals.pulse", .value = .{ .int = 70 } },
        .{ .kind = .set, .wall = 103, .path = "name", .value = .{ .string = "Ada" } },
    });
    try expectBothWays(
        "{\"name\":\"Ada\",\"vitals\":{\"bp\":{\"diastolic\":82,\"systolic\":128},\"pulse\":70}}",
        &ops,
    );
}

test "on a prefix collision the deeper path wins the view" {
    var ops = build(&.{
        .{ .kind = .set, .wall = 100, .path = "a", .value = .{ .string = "scalar" } },
        .{ .kind = .set, .wall = 101, .path = "a.b", .value = .{ .int = 1 } },
    });
    try expectBothWays("{\"a\":{\"b\":1}}", &ops);

    // ...and the shadowed scalar is still THERE, which is the point: the view
    // dropped it, the state did not.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try fold(a, a, &ops, "", "patients", "p1");
    try std.testing.expectEqualStrings("scalar", state.get("a").?.register.string);
}

test "ops for other documents are ignored" {
    const spec: TestOp = .{ .kind = .set, .wall = 100, .path = "name", .value = .{ .string = "mine" } };
    const mine = spec.op();
    var other = mine;
    other.doc = "p2";
    other.hlc = .{ .wall = 900, .counter = 0 };
    other.value = .{ .string = "theirs" };
    var ops = [_]Op{ mine, other };
    try expectBothWays("{\"name\":\"mine\"}", &ops);
}

test "the whole fold is order-independent on a long mixed history" {
    var ops = build(&.{
        .{ .kind = .set, .wall = 10, .device = 1, .path = "name", .value = .{ .string = "Ada" } },
        .{ .kind = .inc, .wall = 20, .device = 2, .path = "votes", .value = .{ .int = 3 } },
        .{ .kind = .sadd, .wall = 30, .device = 3, .path = "tags", .value = .{ .string = "x" } },
        .{ .kind = .set, .wall = 40, .device = 4, .path = "vitals.pulse", .value = .{ .int = 60 } },
        .{ .kind = .inc, .wall = 50, .device = 5, .path = "votes", .value = .{ .int = 4 } },
        .{ .kind = .srem, .wall = 60, .device = 6, .path = "tags", .value = .{ .string = "x" } },
        .{ .kind = .sadd, .wall = 70, .device = 7, .path = "tags", .value = .{ .string = "y" } },
        .{ .kind = .del, .wall = 80, .device = 8, .path = "name" },
        .{ .kind = .set, .wall = 90, .device = 9, .path = "name", .value = .{ .string = "Grace" } },
    });
    const expected = "{\"name\":\"Grace\",\"tags\":[\"y\"],\"vitals\":{\"pulse\":60},\"votes\":7}";
    try expectBothWays(expected, &ops);

    // And in a third, shuffled order — reversal alone can hide an order
    // dependence that only shows up on an interleaving.
    var rng = std.Random.DefaultPrng.init(0xC0FFEE);
    for (0..32) |_| {
        rng.random().shuffle(Op, &ops);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectEqualStrings(expected, try renderOf(arena.allocator(), &ops));
    }
}

test "a prefix collision renders one key, and the document parses" {
    // THE REGRESSION THIS GUARDS
    //
    // `renderLevel` groups paths sharing a segment by walking a contiguous
    // run. Under a plain byte sort that run is not contiguous: `.` is 0x2E, so
    // `a-x` (`-` is 0x2D) sorts between `a` and `a.b` and splits it, and the
    // renderer emitted the key `a` twice —
    //
    //     {"a":1,"a-x":2,"a":{"b":3}}
    //
    // which std.json rejects as DuplicateField. The engine could therefore
    // render a legitimate document that a strict client could not parse at
    // all. Found by the JavaScript SDK's differential tests.
    //
    // `a0y` is here as well as `a-x` so the test covers a neighbour sorting
    // AFTER the separator as well as one sorting before it ('0' is 0x30).
    var ops = build(&.{
        .{ .kind = .set, .wall = 100, .path = "a", .value = .{ .int = 1 } },
        .{ .kind = .set, .wall = 101, .path = "a-x", .value = .{ .int = 2 } },
        .{ .kind = .set, .wall = 102, .path = "a.b", .value = .{ .int = 3 } },
        .{ .kind = .set, .wall = 103, .path = "a0y", .value = .{ .int = 4 } },
        .{ .kind = .set, .wall = 104, .path = "a.c", .value = .{ .int = 5 } },
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try fold(a, a, &ops, "", "patients", "p1");

    var out: std.ArrayList(u8) = .empty;
    try renderJson(a, &state, &out);

    // It must PARSE — strictly, with duplicate detection on. That is the
    // assertion the old code failed.
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out.items, .{});
    const obj = parsed.value.object;

    // The deeper path wins the view at `a`, as the merge rules promise, while
    // both separator-adjacent neighbours keep their own keys.
    try std.testing.expectEqual(@as(usize, 3), obj.count());
    try std.testing.expectEqual(@as(i64, 3), obj.get("a").?.object.get("b").?.integer);
    try std.testing.expectEqual(@as(i64, 5), obj.get("a").?.object.get("c").?.integer);
    try std.testing.expectEqual(@as(i64, 2), obj.get("a-x").?.integer);
    try std.testing.expectEqual(@as(i64, 4), obj.get("a0y").?.integer);

    // And the shadowed scalar is still in the STATE, as the sibling test above
    // asserts for the simple case.
    try std.testing.expectEqual(@as(i64, 1), state.get("a").?.register.int);
}
