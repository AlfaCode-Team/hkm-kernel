//! The local query language: predicates, ordering, paging and projection over
//! the materialised documents of a realm, with an optional in-memory index.
//!
//! THE SHAPE OF THE THING
//! ----------------------
//!     Predicate   a tree of leaves (eq ne lt lte gt gte contains prefix in
//!                 exists missing) joined by and_ / or_ / not_
//!     Query       collection [+ partition] + where + order_by + limit/offset
//!                 + select + include_deleted
//!     Catalog     an optional, explicitly built snapshot of every document
//!                 with one sorted index per declared path
//!     Result      rows, each self-contained (its JSON text lives in the
//!                 caller's arena), plus the match count and type diagnostics
//!
//! WHERE THE WORK HAPPENS
//! ----------------------
//! Without a Catalog a query folds each candidate document straight from the
//! store, evaluates it and keeps only what it needs. Nothing is retained, so a
//! one-off query costs one fold of the collection and no extra memory.
//!
//! With a Catalog the documents are folded ONCE into a snapshot and reused by
//! later queries, for as long as the store's change stamp is unchanged. A write
//! invalidates the snapshot and the next query rebuilds it. A catalog pays off
//! when reads outnumber writes; under a write-heavy load a plain scan is the
//! better choice, and nothing here makes the wrong choice silently.
//!
//! THE COMPARISON RULES (decided here, tested in this file)
//! --------------------------------------------------------
//!  1. TYPES ARE CLASSES. null, boolean, number, text, binary and json are the
//!     six classes. An int and a float are both `number`; every other tag is
//!     its own class. There is NO coercion between classes: `"3"` is never
//!     equal to `3`, and `lt 5` never matches the text `"4"`.
//!  2. A LEAF WHOSE FIELD HAS A DIFFERENT CLASS FROM ITS LITERAL IS FALSE, AND
//!     IT IS COUNTED. `Stats.type_mismatches` says how many leaf evaluations
//!     hit that case, so a query that quietly finds nothing because of a type
//!     mismatch is visible rather than silent. `eq`, `ne` and the orderings all
//!     count; `in` counts when no literal shares the field's class.
//!  3. ORDERING OPERATORS are defined for number, text, binary and boolean
//!     only. A literal of class null or json is refused at validation time
//!     (`error.NotOrderable`) rather than given a meaningless answer.
//!  4. `ne` IS NOT "NOT eq". `ne` needs a field of the SAME class as the
//!     literal and not equal to it, so `ne 3` does not match the text `"3"`,
//!     and does not match a missing field. Use `not_` for the complement.
//!  5. MISSING: a path with no field matches no comparison, `ne` included.
//!     `missing` matches it. `exists` is true for a present null.
//!  6. A PATH IS RESOLVED THE WAY THE VIEW SHOWS IT. A field whose path is a
//!     proper prefix of a deeper field is an OBJECT in the rendered view, so
//!     it is not comparable (counted as a mismatch) but `exists` is true. A
//!     field that is a set is comparable only through `contains`.
//!  7. NaN is incomparable with everything, itself included. A NaN FIELD
//!     matches no comparison and is not counted as a mismatch (it has the right
//!     class). A NaN LITERAL is refused at validation time.
//!  8. A json leaf is opaque. Paths do NOT reach inside it. Write a field path
//!     if the parts must be queryable (the value.zig rule).
//!  9. Int/float comparison is EXACT. `2^53 + 1` is greater than the float
//!     `2^53`, not equal to it, because the comparison does not round the int.
//!
//! ORDERING
//! --------
//! `order_by` sorts on a TOTAL order over values: classes ranked null <
//! boolean < number < text < binary < json, NaN after every other number, NaN
//! equal to NaN. Documents that have no SCALAR at the order path (absent,
//! an object, or a set) sort after every document that has one, in BOTH
//! directions. A present null is a value and sorts first ascending. Ties, and
//! every document in a query with no `order_by`, sort by
//! (partition, collection, doc) ascending, in both directions. The order is
//! total, so paging with limit and offset covers every document exactly once.
//!
//! DELETED DOCUMENTS
//! -----------------
//! A document with no existing fields is left out by default. That covers a
//! `docdel` tombstone and a document whose fields were all `del`eted. With
//! `include_deleted` those documents are returned, with `Row.deleted` set when
//! the newest state is a tombstone. Their JSON is `{}`.
//!
//! THE INDEX
//! ---------
//! `Catalog.ensureIndex(store, path)` declares an index. It is in memory only,
//! is rebuilt with the snapshot, and is never persisted: the on-disk format is
//! not touched. An index is one entry per document that has a SCALAR at the
//! path, each entry a (Value, u32) pair, so about `@sizeOf(Entry)` bytes per
//! document per index. The snapshot itself costs more than the indexes: it is
//! the folded DocState of every document in the store. See the report.
//!
//! An index only narrows candidates. A top-level `eq`, `lt`, `lte`, `gt` or
//! `gte` on an indexed path, or a conjunct of a top-level `and_`, selects a
//! range; every candidate is then evaluated against the FULL predicate, so the
//! answer does not depend on whether an index exists. The test
//! "indexed and scan agree" holds the code to that.
//!
//! THE JSON WIRE FORM
//! ------------------
//!     {"collection":"vitals", "partition":"acme.ward4", "deep":false,
//!      "where": {"and":[ {"gt":["temp", 38]}, {"eq":["ward", "4"]} ]},
//!      "order_by": {"path":"at", "dir":"desc"}, "limit":20, "offset":0,
//!      "select":["temp","at"], "include_deleted":false}
//!
//! A predicate is an object with exactly ONE key. An unknown key, an unknown
//! operator or a malformed shape is a named error, never a predicate that is
//! silently true or false. Bytes are `{"$b64":"..."}`. Any other object or
//! array literal is a canonical json leaf.
//!
//! LIFETIMES
//! ---------
//! Everything a query returns is allocated in the caller's arena. A Catalog's
//! snapshot is owned by the catalog and is replaced when the store changes:
//! results from a catalog query do not borrow it, because each row carries its
//! own JSON text.
//!
//! THE STORE SEAM
//! --------------
//! `store.zig` keeps its document index private (`ensureIndex`, `docOps`,
//! `splitKey`). This file reads the public `doc_index` and `log` fields
//! directly, and calls `Store.document` to make the index current. Those are
//! the three things it depends on; see query-INTEGRATION.md.

const std = @import("std");
const crdt = @import("crdt.zig");
const op_mod = @import("op.zig");
const value_mod = @import("value.zig");
const ids = @import("ids.zig");
const scope = @import("scope.zig");
const store_mod = @import("store.zig");

const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const Value = value_mod.Value;
const DocState = crdt.DocState;
const Store = store_mod.Store;
const Op = op_mod.Op;

pub const QueryError = error{
    /// Not JSON at all.
    MalformedJson,
    /// JSON, but not the shape a query or a predicate has.
    MalformedQuery,
    /// A predicate key this engine does not define.
    UnknownOperator,
    /// A key of the query object that is not a query field.
    UnknownKey,
    MissingCollection,
    InvalidCollection,
    InvalidPartition,
    InvalidPath,
    /// NaN, an integer outside i64, or a literal of the wrong type for its
    /// operator (`prefix` needs text).
    InvalidLiteral,
    /// `lt`, `lte`, `gt` or `gte` against a literal that has no order.
    NotOrderable,
    InvalidDirection,
    InvalidLimit,
    InvalidOffset,
    /// The store's document index could not be brought up to date.
    IndexUnavailable,
    /// The renderer could not print a value into its fixed buffer.
    ValueTooLongToRender,
} || Allocator.Error;

// ───────────────────────────── classes and comparison ─────────────────────

/// The six classes a value can belong to. The declaration order IS the rank
/// used by the total order, so do not reorder it.
pub const Class = enum(u8) { null_, boolean, number, text, binary, json };

pub fn classOf(v: Value) Class {
    return switch (v) {
        .null => .null_,
        .bool => .boolean,
        .int, .float => .number,
        .string => .text,
        .bytes => .binary,
        .json => .json,
    };
}

fn orderable(c: Class) bool {
    return switch (c) {
        .boolean, .number, .text, .binary => true,
        .null_, .json => false,
    };
}

fn isNan(v: Value) bool {
    return switch (v) {
        .float => |f| std.math.isNan(f),
        else => false,
    };
}

/// Exact comparison of an i64 with an f64. The float is never rounded to an
/// int, so `2^53 + 1` against `2^53` comes out greater. Null for a NaN.
pub fn cmpIntFloat(i: i64, f: f64) ?Order {
    if (std.math.isNan(f)) return null;
    // 2^63 is exactly representable; every i64 is below it.
    if (f >= 9223372036854775808.0) return .lt;
    // -2^63 is i64's minimum and IS in range; anything below it is under all i64.
    if (f < -9223372036854775808.0) return .gt;
    const ft = @trunc(f);
    const fi: i64 = @intFromFloat(ft);
    if (i < fi) return .lt;
    if (i > fi) return .gt;
    const frac = f - ft;
    if (frac > 0) return .lt;
    if (frac < 0) return .gt;
    return .eq;
}

/// Type-aware comparison. Null when there is no order between the two values:
/// different classes (no coercion), or a NaN on either side.
pub fn compare(a: Value, b: Value) ?Order {
    if (classOf(a) != classOf(b)) return null;
    return switch (a) {
        .null => .eq,
        .bool => |x| std.math.order(@intFromBool(x), @intFromBool(b.bool)),
        .int => |x| switch (b) {
            .int => |y| std.math.order(x, y),
            .float => |y| cmpIntFloat(x, y),
            else => null,
        },
        .float => |x| switch (b) {
            .float => |y| if (std.math.isNan(x) or std.math.isNan(y)) null else std.math.order(x, y),
            .int => |y| if (cmpIntFloat(y, x)) |o| o.invert() else null,
            else => null,
        },
        .string => |x| std.mem.order(u8, x, b.string),
        .bytes => |x| std.mem.order(u8, x, b.bytes),
        .json => |x| std.mem.order(u8, x, b.json),
    };
}

/// A TOTAL order over every value, for sorting and for the index. Classes are
/// ranked by declaration order. Within the number class NaN sorts after every
/// other number and equals NaN. Everything else is `compare`.
pub fn totalOrder(a: Value, b: Value) Order {
    const ca = classOf(a);
    const cb = classOf(b);
    if (ca != cb) return std.math.order(@intFromEnum(ca), @intFromEnum(cb));
    if (ca == .number) {
        const an = isNan(a);
        const bn = isNan(b);
        if (an or bn) return std.math.order(@intFromBool(an), @intFromBool(bn));
    }
    return compare(a, b) orelse .eq;
}

// ───────────────────────────── field lookup ───────────────────────────────

/// What a path means in a document's rendered view.
pub const Lookup = union(enum) {
    absent,
    /// A register or a counter, as the view shows it.
    scalar: Value,
    /// Deeper fields sit under this path, so it is an object in the view.
    object,
    /// A set field. Comparable only through `contains`.
    set: std.StringArrayHashMapUnmanaged(Value),
};

fn hasChild(state: *const DocState, path: []const u8) bool {
    for (state.fields.keys()) |k| {
        if (k.len > path.len and k[path.len] == '.' and std.mem.startsWith(u8, k, path)) return true;
    }
    return false;
}

pub fn lookup(state: *const DocState, path: []const u8) Lookup {
    if (hasChild(state, path)) return .object;
    const f = state.fields.get(path) orelse return .absent;
    return switch (f) {
        .register => |v| .{ .scalar = v },
        .counter => |c| .{ .scalar = c.toValue() },
        .members => |m| .{ .set = m },
    };
}

fn isAbsent(l: Lookup) bool {
    return switch (l) {
        .absent => true,
        else => false,
    };
}

// ───────────────────────────── predicates ─────────────────────────────────

pub const Stats = struct {
    /// Leaf evaluations where a field was present with a different class from
    /// the literal, or was an object or set where a scalar was asked for.
    type_mismatches: usize = 0,
};

pub const Predicate = union(enum) {
    eq: Cmp,
    ne: Cmp,
    lt: Cmp,
    lte: Cmp,
    gt: Cmp,
    gte: Cmp,
    /// A text field containing the literal text, or a set containing the member.
    contains: Cmp,
    /// A text field starting with the literal text.
    prefix: Cmp,
    exists: []const u8,
    missing: []const u8,
    /// The field equals one of the literals.
    in: In,
    and_: []const Predicate,
    or_: []const Predicate,
    not_: *const Predicate,

    pub const Cmp = struct { path: []const u8, value: Value };
    pub const In = struct { path: []const u8, values: []const Value };
};

const CmpOp = enum { eq, ne, lt, lte, gt, gte };

fn compareLeaf(op: CmpOp, l: Lookup, lit: Value, stats: *Stats) bool {
    switch (l) {
        .absent => return false,
        .object, .set => {
            stats.type_mismatches += 1;
            return false;
        },
        .scalar => |v| {
            if (classOf(v) != classOf(lit)) {
                stats.type_mismatches += 1;
                return false;
            }
            const ord = compare(v, lit) orelse return false; // a NaN field
            return switch (op) {
                .eq => ord == .eq,
                .ne => ord != .eq,
                .lt => ord == .lt,
                .lte => ord != .gt,
                .gt => ord == .gt,
                .gte => ord != .lt,
            };
        },
    }
}

fn containsLeaf(l: Lookup, lit: Value, stats: *Stats) bool {
    return switch (l) {
        .absent => false,
        .object => blk: {
            stats.type_mismatches += 1;
            break :blk false;
        },
        .set => |m| blk: {
            for (m.values()) |member| if (member.eql(lit)) break :blk true;
            break :blk false;
        },
        .scalar => |v| switch (v) {
            .string => |s| blk: {
                if (lit != .string) {
                    stats.type_mismatches += 1;
                    break :blk false;
                }
                break :blk std.mem.indexOf(u8, s, lit.string) != null;
            },
            else => blk: {
                stats.type_mismatches += 1;
                break :blk false;
            },
        },
    };
}

fn prefixLeaf(l: Lookup, lit: Value, stats: *Stats) bool {
    if (lit != .string) return false; // refused by validate; kept total anyway
    return switch (l) {
        .absent => false,
        .scalar => |v| switch (v) {
            .string => |s| std.mem.startsWith(u8, s, lit.string),
            else => blk: {
                stats.type_mismatches += 1;
                break :blk false;
            },
        },
        .object, .set => blk: {
            stats.type_mismatches += 1;
            break :blk false;
        },
    };
}

fn inLeaf(l: Lookup, values: []const Value, stats: *Stats) bool {
    return switch (l) {
        .absent => false,
        .object, .set => blk: {
            stats.type_mismatches += 1;
            break :blk false;
        },
        .scalar => |v| blk: {
            const c = classOf(v);
            var class_seen = false;
            for (values) |lit| {
                if (classOf(lit) != c) continue;
                class_seen = true;
                if (compare(v, lit)) |o| if (o == .eq) break :blk true;
            }
            if (!class_seen) stats.type_mismatches += 1;
            break :blk false;
        },
    };
}

/// Evaluate a predicate against one materialised document.
pub fn matches(pred: Predicate, state: *const DocState, stats: *Stats) bool {
    return switch (pred) {
        .eq => |c| compareLeaf(.eq, lookup(state, c.path), c.value, stats),
        .ne => |c| compareLeaf(.ne, lookup(state, c.path), c.value, stats),
        .lt => |c| compareLeaf(.lt, lookup(state, c.path), c.value, stats),
        .lte => |c| compareLeaf(.lte, lookup(state, c.path), c.value, stats),
        .gt => |c| compareLeaf(.gt, lookup(state, c.path), c.value, stats),
        .gte => |c| compareLeaf(.gte, lookup(state, c.path), c.value, stats),
        .contains => |c| containsLeaf(lookup(state, c.path), c.value, stats),
        .prefix => |c| prefixLeaf(lookup(state, c.path), c.value, stats),
        .exists => |p| !isAbsent(lookup(state, p)),
        .missing => |p| isAbsent(lookup(state, p)),
        .in => |i| inLeaf(lookup(state, i.path), i.values, stats),
        .and_ => |list| blk: {
            for (list) |p| if (!matches(p, state, stats)) break :blk false;
            break :blk true;
        },
        .or_ => |list| blk: {
            for (list) |p| if (matches(p, state, stats)) break :blk true;
            break :blk false;
        },
        .not_ => |p| !matches(p.*, state, stats),
    };
}

const max_depth: usize = 64;

fn checkPath(p: []const u8) QueryError!void {
    if (p.len == 0) return error.InvalidPath;
    ids.validatePath(p) catch return error.InvalidPath;
}

fn checkCmp(c: Predicate.Cmp) QueryError!void {
    try checkPath(c.path);
    if (isNan(c.value)) return error.InvalidLiteral;
}

/// Refuse a predicate the engine cannot give a meaningful answer to. Called on
/// every query before it runs; parsing calls it too.
pub fn validatePredicate(pred: Predicate) QueryError!void {
    switch (pred) {
        .eq, .ne, .contains => |c| try checkCmp(c),
        .lt, .lte, .gt, .gte => |c| {
            try checkCmp(c);
            if (!orderable(classOf(c.value))) return error.NotOrderable;
        },
        .prefix => |c| {
            try checkCmp(c);
            if (c.value != .string) return error.InvalidLiteral;
        },
        .exists => |p| try checkPath(p),
        .missing => |p| try checkPath(p),
        .in => |i| {
            try checkPath(i.path);
            for (i.values) |v| if (isNan(v)) return error.InvalidLiteral;
        },
        .and_ => |list| for (list) |p| try validatePredicate(p),
        .or_ => |list| for (list) |p| try validatePredicate(p),
        .not_ => |p| try validatePredicate(p.*),
    }
}

// ───────────────────────────── queries ────────────────────────────────────

pub const Direction = enum { asc, desc };

pub const OrderBy = struct {
    path: []const u8,
    dir: Direction = .asc,
};

pub const Query = struct {
    collection: []const u8,
    /// Null means every partition. "" is the realm's default partition.
    partition: ?[]const u8 = null,
    /// With a partition set, also match every scope beneath it.
    partition_deep: bool = false,
    /// Null matches every document.
    where: ?Predicate = null,
    order_by: ?OrderBy = null,
    limit: ?usize = null,
    offset: usize = 0,
    /// Paths to keep. A path keeps itself and everything beneath it. Empty
    /// keeps the whole document.
    select: []const []const u8 = &.{},
    include_deleted: bool = false,
};

pub fn validateQuery(q: Query) QueryError!void {
    if (q.collection.len == 0) return error.MissingCollection;
    ids.validateName(q.collection) catch return error.InvalidCollection;
    if (q.partition) |p| scope.validate(p) catch return error.InvalidPartition;
    if (q.where) |w| try validatePredicate(w);
    if (q.order_by) |o| try checkPath(o.path);
    for (q.select) |p| try checkPath(p);
}

pub const Row = struct {
    partition: []const u8,
    collection: []const u8,
    doc: []const u8,
    /// The newest state is a tombstone. Only ever true under include_deleted.
    deleted: bool,
    /// The rendered JSON view, projected when `select` is set. Arena-owned.
    json: []const u8,
};

pub const Result = struct {
    rows: []const Row,
    /// Matches before `offset` and `limit` were applied.
    matched: usize,
    stats: Stats,
};

// ───────────────────────────── the store seam ─────────────────────────────

const KeyParts = struct { partition: []const u8, collection: []const u8, doc: []const u8 };

/// Split a joined index key (partition, collection, doc, NUL-separated).
fn splitKey(key: []const u8) KeyParts {
    var it = std.mem.splitScalar(u8, key, 0);
    return .{
        .partition = it.next() orelse "",
        .collection = it.next() orelse "",
        .doc = it.next() orelse "",
    };
}

/// Make the store's document index current, then report whether it is. The
/// store only rebuilds a dirty index on a read, and `document` is the public
/// read that does it: the empty triple cannot exist, so it allocates nothing.
fn ensureReady(store: *Store, gpa: Allocator) QueryError!void {
    _ = store.document(gpa, "", "", "") catch return error.IndexUnavailable;
    if (store.index_dirty) return error.IndexUnavailable;
}

/// The ops of one document, decoded from the log. They borrow the log buffer,
/// so they are only good for the duration of the fold that consumes them.
fn decodeOps(store: *const Store, arena: Allocator, list: []const u32) Allocator.Error![]Op {
    var out = try arena.alloc(Op, list.len);
    var n: usize = 0;
    for (list) |idx| {
        if (idx >= store.log.entries.items.len) continue;
        const o = store.log.opAt(store.log.entries.items[idx]) catch continue;
        out[n] = o;
        n += 1;
    }
    return out[0..n];
}

fn partitionMatches(q: Query, p: []const u8) bool {
    const want = q.partition orelse return true;
    if (q.partition_deep) return scope.covers(want, p);
    return std.mem.eql(u8, want, p);
}

/// Only documents with an existing state, unless the query asks for tombstones
/// too. See the module comment on deleted documents.
fn gate(q: Query, state: *const DocState) bool {
    return state.exists() or q.include_deleted;
}

// ───────────────────────────── matches and sorting ────────────────────────

const DocRef = struct { partition: []const u8, collection: []const u8, doc: []const u8 };

const Match = struct {
    ref: DocRef,
    deleted: bool,
    /// Order key, arena-owned. Null when there is no scalar at the order path.
    key: ?Value,
    /// Scan mode: the doc's log indices. Catalog mode: unused.
    log: []const u32 = &.{},
    /// Catalog mode: the snapshot slot. Scan mode: unused.
    snap: usize = 0,
};

const SortCtx = struct { desc: bool, ordered: bool };

fn cmpRef(a: DocRef, b: DocRef) Order {
    const p = std.mem.order(u8, a.partition, b.partition);
    if (p != .eq) return p;
    const c = std.mem.order(u8, a.collection, b.collection);
    if (c != .eq) return c;
    return std.mem.order(u8, a.doc, b.doc);
}

fn cmpMatch(ctx: SortCtx, a: Match, b: Match) Order {
    if (ctx.ordered) {
        if (a.key) |ka| {
            if (b.key) |kb| {
                var o = totalOrder(ka, kb);
                if (ctx.desc) o = o.invert();
                if (o != .eq) return o;
            } else return .lt;
        } else if (b.key != null) return .gt;
    }
    return cmpRef(a.ref, b.ref);
}

fn sortKey(arena: Allocator, q: Query, state: *const DocState) Allocator.Error!?Value {
    const ob = q.order_by orelse return null;
    return switch (lookup(state, ob.path)) {
        .scalar => |v| try v.dupe(arena),
        else => null,
    };
}

fn project(arena: Allocator, state: *const DocState, select: []const []const u8) Allocator.Error!DocState {
    var out = DocState.init(arena);
    out.deleted = state.deleted;
    const keys = state.fields.keys();
    const vals = state.fields.values();
    for (keys, vals) |k, v| {
        for (select) |p| {
            const keep = (k.len == p.len and std.mem.eql(u8, k, p)) or
                (k.len > p.len and k[p.len] == '.' and std.mem.startsWith(u8, k, p));
            if (keep) {
                try out.fields.put(arena, k, v);
                break;
            }
        }
    }
    return out;
}

fn renderRow(arena: Allocator, q: Query, m: Match, state: *const DocState) QueryError!Row {
    var view: DocState = if (q.select.len > 0) try project(arena, state, q.select) else state.*;
    var out: std.ArrayList(u8) = .empty;
    try crdt.renderJson(arena, &view, &out);
    return .{
        .partition = try arena.dupe(u8, m.ref.partition),
        .collection = try arena.dupe(u8, m.ref.collection),
        .doc = try arena.dupe(u8, m.ref.doc),
        .deleted = m.deleted,
        .json = try out.toOwnedSlice(arena),
    };
}

const Source = union(enum) {
    store: *Store,
    catalog: *const Catalog,
};

/// Sort, page and render. Only the page is rendered, so a query that matches a
/// million documents and returns twenty renders twenty.
fn finish(arena: Allocator, q: Query, matches_: []Match, src: Source, stats: Stats) QueryError!Result {
    const ctx: SortCtx = .{ .desc = if (q.order_by) |o| o.dir == .desc else false, .ordered = q.order_by != null };
    std.mem.sort(Match, matches_, ctx, struct {
        fn lt(c: SortCtx, a: Match, b: Match) bool {
            return cmpMatch(c, a, b) == .lt;
        }
    }.lt);

    const total = matches_.len;
    const start = @min(q.offset, total);
    const end = if (q.limit) |l| @min(total, start +| l) else total;
    const rows = try arena.alloc(Row, end - start);
    for (matches_[start..end], 0..) |m, i| {
        switch (src) {
            .store => |s| {
                const ops = try decodeOps(s, arena, m.log);
                var state = try crdt.fold(arena, arena, ops, m.ref.partition, m.ref.collection, m.ref.doc);
                rows[i] = try renderRow(arena, q, m, &state);
            },
            .catalog => |c| {
                const d = c.docs[m.snap];
                rows[i] = try renderRow(arena, q, m, &d.state);
            },
        }
    }
    return .{ .rows = rows, .matched = total, .stats = stats };
}

// ───────────────────────────── scan execution ─────────────────────────────

/// Run a query by folding every candidate document from the store. Retains
/// nothing between calls.
///
/// `gpa` holds per-document scratch and is freed as it goes. `arena` holds the
/// result and must outlive it.
pub fn execute(gpa: Allocator, arena: Allocator, store: *Store, q: Query) QueryError!Result {
    try validateQuery(q);
    try ensureReady(store, gpa);

    var stats: Stats = .{};
    var matches_: std.ArrayList(Match) = .empty;
    var it = store.doc_index.iterator();
    while (it.next()) |e| {
        const parts = splitKey(e.key_ptr.*);
        if (!partitionMatches(q, parts.partition)) continue;
        if (!std.mem.eql(u8, parts.collection, q.collection)) continue;

        var doc_arena = std.heap.ArenaAllocator.init(gpa);
        defer doc_arena.deinit();
        const da = doc_arena.allocator();
        const list = e.value_ptr.items;
        const ops = try decodeOps(store, da, list);
        const state = try crdt.fold(da, da, ops, parts.partition, parts.collection, parts.doc);
        if (!gate(q, &state)) continue;
        if (q.where) |w| if (!matches(w, &state, &stats)) continue;

        try matches_.append(arena, .{
            .ref = .{
                .partition = try arena.dupe(u8, parts.partition),
                .collection = try arena.dupe(u8, parts.collection),
                .doc = try arena.dupe(u8, parts.doc),
            },
            .deleted = state.deleted,
            .key = try sortKey(arena, q, &state),
            .log = list,
        });
    }
    return finish(arena, q, matches_.items, .{ .store = store }, stats);
}

// ───────────────────────────── the catalog ────────────────────────────────

/// One folded document in a catalog snapshot.
pub const Snap = struct {
    partition: []const u8,
    collection: []const u8,
    doc: []const u8,
    state: DocState,
};

/// An index entry: the scalar at the path, and which snapshot slot it belongs
/// to. `@sizeOf(Entry)` bytes per document per index.
pub const Entry = struct {
    key: Value,
    doc: u32,
};

const PathIndex = struct {
    entries: []const Entry,
};

/// What makes a snapshot stale. Any accepted write, remote apply or compaction
/// moves one of these.
const Stamp = struct {
    gen: u32,
    entries: usize,
    last_seq: u64,

    fn eql(a: Stamp, b: Stamp) bool {
        return a.gen == b.gen and a.entries == b.entries and a.last_seq == b.last_seq;
    }
};

fn stampOf(store: *const Store) Stamp {
    return .{
        .gen = store.change_generation,
        .entries = store.log.entries.items.len,
        .last_seq = store.log.lastSeq(),
    };
}

/// Rank of a value's class, as a usable index into a sorted run.
fn rankOf(v: Value) usize {
    return @intFromEnum(classOf(v));
}

/// First entry whose key is not below `lit` in the total order.
fn lowerLt(entries: []const Entry, lit: Value) usize {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (totalOrder(entries[mid].key, lit) == .lt) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// First entry whose key is above `lit` in the total order.
fn upperLe(entries: []const Entry, lit: Value) usize {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (totalOrder(entries[mid].key, lit) != .gt) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// First entry whose class rank is at least `r`.
fn firstRankGe(entries: []const Entry, r: usize) usize {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (rankOf(entries[mid].key) < r) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// First entry whose class rank is above `r`.
fn firstRankGt(entries: []const Entry, r: usize) usize {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (rankOf(entries[mid].key) <= r) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// The entries a comparison can match, as one contiguous run of the sorted
/// index. The run never crosses a class: the rank bounds fence it. The caller
/// has already refused NaN literals.
fn rangeOf(entries: []const Entry, op: CmpOp, lit: Value) []const Entry {
    const r = rankOf(lit);
    return switch (op) {
        .eq => entries[lowerLt(entries, lit)..upperLe(entries, lit)],
        .lt => entries[firstRankGe(entries, r)..lowerLt(entries, lit)],
        .lte => entries[firstRankGe(entries, r)..upperLe(entries, lit)],
        .gt => entries[upperLe(entries, lit)..firstRankGt(entries, r)],
        .gte => entries[lowerLt(entries, lit)..firstRankGt(entries, r)],
        .ne => entries[0..0],
    };
}

fn entryLess(_: void, a: Entry, b: Entry) bool {
    return totalOrder(a.key, b.key) == .lt;
}

/// A long-lived snapshot of every document in a store, with optional indexes.
///
/// Owned by the caller, one per store. It is rebuilt by `refresh` (called by
/// `execute`) whenever the store's change stamp moves. Results returned from
/// `execute` do not borrow the snapshot, but a Catalog's internal storage is
/// replaced on rebuild, so do not hold `Snap` pointers across a write.
pub const Catalog = struct {
    gpa: Allocator,
    arena_state: std.heap.ArenaAllocator,
    /// Declared index paths, gpa-owned. `indexes` is parallel to this.
    declared: std.ArrayList([]u8) = .empty,
    indexes: std.ArrayList(PathIndex) = .empty,
    docs: []const Snap = &.{},
    stamp: ?Stamp = null,
    /// Queries answered by an index range rather than a snapshot scan.
    index_runs: usize = 0,

    pub fn init(gpa: Allocator) Catalog {
        return .{ .gpa = gpa, .arena_state = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Catalog) void {
        for (self.declared.items) |p| self.gpa.free(p);
        self.declared.deinit(self.gpa);
        self.indexes.deinit(self.gpa);
        self.arena_state.deinit();
        self.* = undefined;
    }

    /// Declare an index on `path` and build it now. Declaring an existing path
    /// is a no-op. The index survives rebuilds.
    pub fn ensureIndex(self: *Catalog, store: *Store, path: []const u8) QueryError!void {
        try checkPath(path);
        try self.refresh(store);
        for (self.declared.items) |p| if (std.mem.eql(u8, p, path)) return;
        const owned = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned);
        try self.declared.append(self.gpa, owned);
        errdefer _ = self.declared.pop();
        const entries = try self.buildIndex(self.arena_state.allocator(), owned);
        try self.indexes.append(self.gpa, .{ .entries = entries });
    }

    /// Bring the snapshot up to date with the store. Cheap when nothing has
    /// changed: one stamp comparison.
    pub fn refresh(self: *Catalog, store: *Store) QueryError!void {
        try ensureReady(store, self.gpa);
        const stamp = stampOf(store);
        if (self.stamp) |s| if (s.eql(stamp)) return;

        self.stamp = null;
        _ = self.arena_state.reset(.free_all);
        self.docs = &.{};
        self.indexes.clearRetainingCapacity();
        try self.build(store);
        self.stamp = stamp;
    }

    /// Number of folded documents in the current snapshot.
    pub fn documentCount(self: *const Catalog) usize {
        return self.docs.len;
    }

    /// Entries currently held by the declared indexes, across all of them.
    pub fn indexEntryCount(self: *const Catalog) usize {
        var n: usize = 0;
        for (self.indexes.items) |ix| n += ix.entries.len;
        return n;
    }

    fn build(self: *Catalog, store: *Store) QueryError!void {
        const a = self.arena_state.allocator();
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();

        var docs: std.ArrayList(Snap) = .empty;
        var it = store.doc_index.iterator();
        while (it.next()) |e| {
            const parts = splitKey(e.key_ptr.*);
            const ops = try decodeOps(store, sa, e.value_ptr.items);
            const p = try a.dupe(u8, parts.partition);
            const c = try a.dupe(u8, parts.collection);
            const d = try a.dupe(u8, parts.doc);
            const state = try crdt.fold(a, sa, ops, p, c, d);
            try docs.append(a, .{ .partition = p, .collection = c, .doc = d, .state = state });
            _ = scratch.reset(.retain_capacity);
        }
        self.docs = try docs.toOwnedSlice(a);

        for (self.declared.items) |path| {
            const entries = try self.buildIndex(a, path);
            try self.indexes.append(self.gpa, .{ .entries = entries });
        }
    }

    fn buildIndex(self: *const Catalog, a: Allocator, path: []const u8) Allocator.Error![]const Entry {
        var list: std.ArrayList(Entry) = .empty;
        for (self.docs, 0..) |d, i| switch (lookup(&d.state, path)) {
            // NaN is incomparable, so it can never be in a range the planner
            // returns. Leaving it out keeps the index and the evaluator agreeing.
            .scalar => |v| if (!isNan(v)) try list.append(a, .{ .key = v, .doc = @intCast(i) }),
            else => {},
        };
        std.mem.sort(Entry, list.items, {}, entryLess);
        return list.toOwnedSlice(a);
    }

    fn indexFor(self: *const Catalog, path: []const u8) ?[]const Entry {
        for (self.declared.items, 0..) |p, i| {
            if (std.mem.eql(u8, p, path)) return self.indexes.items[i].entries;
        }
        return null;
    }

    /// The index run that answers this predicate, or null when no index can
    /// narrow it. Only a top-level leaf or a conjunct of a top-level `and_`
    /// qualifies. Everything else is a full scan of the snapshot.
    fn plan(self: *const Catalog, pred: Predicate) ?[]const Entry {
        return switch (pred) {
            .eq => |c| self.planCmp(.eq, c),
            .lt => |c| self.planCmp(.lt, c),
            .lte => |c| self.planCmp(.lte, c),
            .gt => |c| self.planCmp(.gt, c),
            .gte => |c| self.planCmp(.gte, c),
            .and_ => |list| blk: {
                for (list) |p| if (self.plan(p)) |r| break :blk r;
                break :blk null;
            },
            else => null,
        };
    }

    fn planCmp(self: *const Catalog, op: CmpOp, c: Predicate.Cmp) ?[]const Entry {
        const entries = self.indexFor(c.path) orelse return null;
        return rangeOf(entries, op, c.value);
    }

    /// Run a query against the snapshot, narrowing by an index when one applies.
    /// Same answer as `execute`, with a different cost.
    pub fn execute(self: *Catalog, arena: Allocator, store: *Store, q: Query) QueryError!Result {
        try validateQuery(q);
        try self.refresh(store);

        var stats: Stats = .{};
        var matches_: std.ArrayList(Match) = .empty;
        const run: ?[]const Entry = if (q.where) |w| self.plan(w) else null;
        if (run) |entries| {
            self.index_runs += 1;
            for (entries) |e| try self.consider(arena, q, e.doc, &matches_, &stats);
        } else {
            for (0..self.docs.len) |i| try self.consider(arena, q, @intCast(i), &matches_, &stats);
        }
        return finish(arena, q, matches_.items, .{ .catalog = self }, stats);
    }

    fn consider(
        self: *const Catalog,
        arena: Allocator,
        q: Query,
        slot: u32,
        matches_: *std.ArrayList(Match),
        stats: *Stats,
    ) QueryError!void {
        const d = self.docs[slot];
        if (!partitionMatches(q, d.partition)) return;
        if (!std.mem.eql(u8, d.collection, q.collection)) return;
        if (!gate(q, &d.state)) return;
        if (q.where) |w| if (!matches(w, &d.state, stats)) return;
        try matches_.append(arena, .{
            .ref = .{ .partition = d.partition, .collection = d.collection, .doc = d.doc },
            .deleted = d.state.deleted,
            .key = try sortKey(arena, q, &d.state),
            .snap = slot,
        });
    }
};

// ───────────────────────────── the JSON wire form ─────────────────────────

const max_json_bytes: usize = 1 << 20;

/// Parse a query from its JSON wire form. Every string is copied into `arena`,
/// so `text` need not outlive the result.
pub fn parseQuery(arena: Allocator, text: []const u8) QueryError!Query {
    if (text.len > max_json_bytes) return error.MalformedQuery;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.MalformedJson;
    if (root != .object) return error.MalformedQuery;

    var q: Query = .{ .collection = "" };
    var saw_collection = false;
    var it = root.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const v = e.value_ptr.*;
        if (std.mem.eql(u8, k, "collection")) {
            q.collection = try asString(arena, v);
            ids.validateName(q.collection) catch return error.InvalidCollection;
            saw_collection = true;
        } else if (std.mem.eql(u8, k, "partition")) {
            if (v == .null) {
                q.partition = null;
            } else {
                const p = try asString(arena, v);
                scope.validate(p) catch return error.InvalidPartition;
                q.partition = p;
            }
        } else if (std.mem.eql(u8, k, "deep")) {
            q.partition_deep = try asBool(v);
        } else if (std.mem.eql(u8, k, "where")) {
            q.where = try parsePredicate(arena, v, 0);
        } else if (std.mem.eql(u8, k, "order_by")) {
            q.order_by = try parseOrderBy(arena, v);
        } else if (std.mem.eql(u8, k, "limit")) {
            q.limit = try asCount(v, error.InvalidLimit);
        } else if (std.mem.eql(u8, k, "offset")) {
            q.offset = try asCount(v, error.InvalidOffset);
        } else if (std.mem.eql(u8, k, "select")) {
            if (v != .array) return error.MalformedQuery;
            const out = try arena.alloc([]const u8, v.array.items.len);
            for (v.array.items, 0..) |item, i| out[i] = try parsePath(arena, item);
            q.select = out;
        } else if (std.mem.eql(u8, k, "include_deleted")) {
            q.include_deleted = try asBool(v);
        } else {
            return error.UnknownKey;
        }
    }
    if (!saw_collection) return error.MissingCollection;
    try validateQuery(q);
    return q;
}

fn asString(arena: Allocator, v: std.json.Value) QueryError![]const u8 {
    if (v != .string) return error.MalformedQuery;
    return arena.dupe(u8, v.string);
}

fn asBool(v: std.json.Value) QueryError!bool {
    if (v != .bool) return error.MalformedQuery;
    return v.bool;
}

fn asCount(v: std.json.Value, err: QueryError) QueryError!usize {
    if (v != .integer) return err;
    if (v.integer < 0) return err;
    return std.math.cast(usize, v.integer) orelse err;
}

fn parsePath(arena: Allocator, v: std.json.Value) QueryError![]const u8 {
    const p = try asString(arena, v);
    try checkPath(p);
    return p;
}

fn parseOrderBy(arena: Allocator, v: std.json.Value) QueryError!OrderBy {
    switch (v) {
        .string => return .{ .path = try parsePath(arena, v) },
        .object => |obj| {
            var path: ?[]const u8 = null;
            var dir: Direction = .asc;
            var it = obj.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "path")) {
                    path = try parsePath(arena, e.value_ptr.*);
                } else if (std.mem.eql(u8, e.key_ptr.*, "dir")) {
                    const d = try asString(arena, e.value_ptr.*);
                    if (std.mem.eql(u8, d, "asc")) {
                        dir = .asc;
                    } else if (std.mem.eql(u8, d, "desc")) {
                        dir = .desc;
                    } else return error.InvalidDirection;
                } else return error.UnknownKey;
            }
            return .{ .path = path orelse return error.MalformedQuery, .dir = dir };
        },
        else => return error.MalformedQuery,
    }
}

fn parsePredicate(arena: Allocator, v: std.json.Value, depth: usize) QueryError!Predicate {
    if (depth > max_depth) return error.MalformedQuery;
    if (v != .object or v.object.count() != 1) return error.MalformedQuery;
    var it = v.object.iterator();
    const e = it.next().?;
    const op = e.key_ptr.*;
    const arg = e.value_ptr.*;

    if (std.mem.eql(u8, op, "eq")) return .{ .eq = try parseCmp(arena, arg) };
    if (std.mem.eql(u8, op, "ne")) return .{ .ne = try parseCmp(arena, arg) };
    if (std.mem.eql(u8, op, "lt")) return .{ .lt = try parseCmp(arena, arg) };
    if (std.mem.eql(u8, op, "lte")) return .{ .lte = try parseCmp(arena, arg) };
    if (std.mem.eql(u8, op, "gt")) return .{ .gt = try parseCmp(arena, arg) };
    if (std.mem.eql(u8, op, "gte")) return .{ .gte = try parseCmp(arena, arg) };
    if (std.mem.eql(u8, op, "contains")) return .{ .contains = try parseCmp(arena, arg) };
    if (std.mem.eql(u8, op, "prefix")) return .{ .prefix = try parseCmp(arena, arg) };
    if (std.mem.eql(u8, op, "in")) return .{ .in = try parseIn(arena, arg) };
    if (std.mem.eql(u8, op, "exists")) return .{ .exists = try parsePath(arena, arg) };
    if (std.mem.eql(u8, op, "missing")) return .{ .missing = try parsePath(arena, arg) };
    if (std.mem.eql(u8, op, "and")) return .{ .and_ = try parseList(arena, arg, depth) };
    if (std.mem.eql(u8, op, "or")) return .{ .or_ = try parseList(arena, arg, depth) };
    if (std.mem.eql(u8, op, "not")) {
        const inner = try arena.create(Predicate);
        inner.* = try parsePredicate(arena, arg, depth + 1);
        return .{ .not_ = inner };
    }
    return error.UnknownOperator;
}

fn parseCmp(arena: Allocator, arg: std.json.Value) QueryError!Predicate.Cmp {
    if (arg != .array or arg.array.items.len != 2) return error.MalformedQuery;
    return .{
        .path = try parsePath(arena, arg.array.items[0]),
        .value = try parseLiteral(arena, arg.array.items[1]),
    };
}

fn parseIn(arena: Allocator, arg: std.json.Value) QueryError!Predicate.In {
    if (arg != .array or arg.array.items.len != 2) return error.MalformedQuery;
    const list = arg.array.items[1];
    if (list != .array) return error.MalformedQuery;
    const values = try arena.alloc(Value, list.array.items.len);
    for (list.array.items, 0..) |item, i| values[i] = try parseLiteral(arena, item);
    return .{ .path = try parsePath(arena, arg.array.items[0]), .values = values };
}

fn parseList(arena: Allocator, arg: std.json.Value, depth: usize) QueryError![]const Predicate {
    if (arg != .array) return error.MalformedQuery;
    const out = try arena.alloc(Predicate, arg.array.items.len);
    for (arg.array.items, 0..) |item, i| out[i] = try parsePredicate(arena, item, depth + 1);
    return out;
}

/// A JSON literal as a Value. Integers stay integers and decimals become floats,
/// so `38` and `38.0` compare equal through the number class. An object with
/// exactly `$b64` is bytes; any other object or array is a canonical json leaf.
pub fn parseLiteral(arena: Allocator, v: std.json.Value) QueryError!Value {
    return switch (v) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .int = i },
        .float => |f| blk: {
            if (std.math.isNan(f) or std.math.isInf(f)) return error.InvalidLiteral;
            break :blk .{ .float = f };
        },
        .number_string => error.InvalidLiteral,
        .string => |s| .{ .string = try arena.dupe(u8, s) },
        .object => |obj| blk: {
            if (obj.count() == 1) if (obj.get("$b64")) |b64| {
                if (b64 != .string) return error.InvalidLiteral;
                const dec = std.base64.standard.Decoder;
                const n = dec.calcSizeForSlice(b64.string) catch return error.InvalidLiteral;
                const buf = try arena.alloc(u8, n);
                dec.decode(buf, b64.string) catch return error.InvalidLiteral;
                break :blk .{ .bytes = buf };
            };
            break :blk try canonicalJson(arena, v);
        },
        .array => try canonicalJson(arena, v),
    };
}

fn canonicalJson(arena: Allocator, v: std.json.Value) QueryError!Value {
    var out: std.ArrayList(u8) = .empty;
    try value_mod.appendCanonical(arena, &out, v);
    return .{ .json = try out.toOwnedSlice(arena) };
}

// ───────────────────────────── tests ──────────────────────────────────────
//
// Each test states an answer a wrong implementation would get wrong. The
// comparison matrix, the missing-path rule and the mismatch counter are checked
// on hand-built documents; the store-backed tests exercise real writes, paging,
// tombstones and the index against a full scan.

const testing = std.testing;

fn setOp(seq: u64, path: []const u8, v: Value) Op {
    return .{
        .device = .{ .raw = 1 },
        .dev_seq = seq,
        .hlc = .{ .wall = seq, .counter = 0 },
        .kind = .set,
        .collection = "c",
        .doc = "d",
        .path = path,
        .value = v,
    };
}

fn opOf(kind: op_mod.Kind, seq: u64, path: []const u8, v: Value) Op {
    var o = setOp(seq, path, v);
    o.kind = kind;
    return o;
}

/// A document carrying one field of every class, plus a set, a counter, a
/// nested object, a NaN and a deliberately absent path.
fn richDoc(arena: Allocator) !DocState {
    const ops = [_]Op{
        setOp(1, "i", .{ .int = 3 }),
        setOp(2, "f", .{ .float = 3.5 }),
        setOp(3, "s", .{ .string = "abc" }),
        setOp(4, "b", .{ .bool = true }),
        setOp(5, "n", .null),
        setOp(6, "by", .{ .bytes = &[_]u8{ 1, 2 } }),
        setOp(7, "j", .{ .json = "{\"a\":1}" }),
        opOf(.sadd, 8, "st", .{ .string = "x" }),
        opOf(.sadd, 9, "st", .{ .string = "y" }),
        opOf(.inc, 10, "c", .{ .int = 5 }),
        setOp(11, "o.k", .{ .int = 1 }),
        setOp(12, "nan", .{ .float = std.math.nan(f64) }),
        setOp(13, "dup", .{ .int = 7 }),
        setOp(14, "dup.deep", .{ .int = 8 }),
    };
    return crdt.fold(arena, arena, &ops, "", "c", "d");
}

fn evalOn(state: *const DocState, pred: Predicate) struct { ok: bool, mism: usize } {
    var st: Stats = .{};
    const ok = matches(pred, state, &st);
    return .{ .ok = ok, .mism = st.type_mismatches };
}

test "int and float compare exactly, with no rounding of the int" {
    try testing.expectEqual(Order.lt, cmpIntFloat(3, 3.5).?);
    try testing.expectEqual(Order.eq, cmpIntFloat(3, 3.0).?);
    try testing.expectEqual(Order.gt, cmpIntFloat(4, 3.5).?);
    // 2^53 + 1 is not representable as a float; it must stay above 2^53.
    try testing.expectEqual(Order.gt, cmpIntFloat(9007199254740993, 9007199254740992.0).?);
    try testing.expectEqual(Order.lt, cmpIntFloat(std.math.maxInt(i64), 9223372036854775808.0).?);
    try testing.expectEqual(Order.eq, cmpIntFloat(std.math.minInt(i64), -9223372036854775808.0).?);
    try testing.expectEqual(Order.gt, cmpIntFloat(0, -3.0 * 1e30));
    try testing.expectEqual(@as(?Order, null), cmpIntFloat(1, std.math.nan(f64)));
    // Negative fractions round toward the correct side of the int.
    try testing.expectEqual(Order.gt, cmpIntFloat(-3, -3.5));
    try testing.expectEqual(Order.lt, cmpIntFloat(-4, -3.5));
}

test "different classes have no order: no coercion between text and numbers" {
    try testing.expectEqual(@as(?Order, null), compare(.{ .string = "3" }, .{ .int = 3 }));
    try testing.expectEqual(@as(?Order, null), compare(.{ .string = "3" }, .{ .float = 3.0 }));
    try testing.expectEqual(@as(?Order, null), compare(.null, .{ .int = 0 }));
    try testing.expectEqual(@as(?Order, null), compare(.{ .bool = false }, .{ .int = 0 }));
    try testing.expectEqual(@as(?Order, null), compare(.{ .bytes = "3" }, .{ .string = "3" }));
    // int and float share a class, so they DO compare.
    try testing.expect(compare(.{ .int = 3 }, .{ .float = 3.0 }) != null);
}

test "NaN has no order with anything, itself included" {
    const nan: Value = .{ .float = std.math.nan(f64) };
    try testing.expectEqual(@as(?Order, null), compare(nan, nan));
    try testing.expectEqual(@as(?Order, null), compare(nan, .{ .int = 1 }));
    try testing.expectEqual(@as(?Order, null), compare(.{ .int = 1 }, nan));
}

test "total order ranks classes, puts NaN after numbers, and equates -0 with 0" {
    const nan: Value = .{ .float = std.math.nan(f64) };
    try testing.expectEqual(Order.lt, totalOrder(.null, .{ .bool = false }));
    try testing.expectEqual(Order.lt, totalOrder(.{ .bool = true }, .{ .int = -100 }));
    try testing.expectEqual(Order.lt, totalOrder(.{ .int = 1_000_000 }, .{ .string = "" }));
    try testing.expectEqual(Order.lt, totalOrder(.{ .string = "z" }, .{ .bytes = "" }));
    try testing.expectEqual(Order.lt, totalOrder(.{ .bytes = "z" }, .{ .json = "" }));
    try testing.expectEqual(Order.lt, totalOrder(.{ .float = 1e300 }, nan));
    try testing.expectEqual(Order.eq, totalOrder(nan, nan));
    try testing.expectEqual(Order.eq, totalOrder(.{ .float = -0.0 }, .{ .int = 0 }));
}

test "every operator against every class, with the mismatches counted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const state = try richDoc(arena_state.allocator());

    // Equality across int and float, and within each class.
    try testing.expect(evalOn(&state, .{ .eq = .{ .path = "i", .value = .{ .int = 3 } } }).ok);
    try testing.expect(evalOn(&state, .{ .eq = .{ .path = "i", .value = .{ .float = 3.0 } } }).ok);
    try testing.expect(evalOn(&state, .{ .eq = .{ .path = "f", .value = .{ .float = 3.5 } } }).ok);
    try testing.expect(evalOn(&state, .{ .eq = .{ .path = "s", .value = .{ .string = "abc" } } }).ok);
    try testing.expect(evalOn(&state, .{ .eq = .{ .path = "b", .value = .{ .bool = true } } }).ok);
    try testing.expect(evalOn(&state, .{ .eq = .{ .path = "n", .value = .null } }).ok);
    try testing.expect(evalOn(&state, .{ .eq = .{ .path = "by", .value = .{ .bytes = &[_]u8{ 1, 2 } } } }).ok);
    try testing.expect(evalOn(&state, .{ .eq = .{ .path = "j", .value = .{ .json = "{\"a\":1}" } } }).ok);
    try testing.expect(evalOn(&state, .{ .eq = .{ .path = "c", .value = .{ .int = 5 } } }).ok);
    // A wrong number is false, not a mismatch.
    const wrong = evalOn(&state, .{ .eq = .{ .path = "i", .value = .{ .int = 4 } } });
    try testing.expect(!wrong.ok);
    try testing.expectEqual(@as(usize, 0), wrong.mism);
    // A different class is false AND counted.
    const cross = evalOn(&state, .{ .eq = .{ .path = "s", .value = .{ .int = 3 } } });
    try testing.expect(!cross.ok);
    try testing.expectEqual(@as(usize, 1), cross.mism);

    // ne: same class and not equal. Different class is false, and counted.
    try testing.expect(evalOn(&state, .{ .ne = .{ .path = "i", .value = .{ .int = 4 } } }).ok);
    try testing.expect(!evalOn(&state, .{ .ne = .{ .path = "i", .value = .{ .int = 3 } } }).ok);
    const ne_cross = evalOn(&state, .{ .ne = .{ .path = "s", .value = .{ .int = 3 } } });
    try testing.expect(!ne_cross.ok);
    try testing.expectEqual(@as(usize, 1), ne_cross.mism);
    // A NaN field matches no comparison, and is NOT a mismatch.
    const nan_ne = evalOn(&state, .{ .ne = .{ .path = "nan", .value = .{ .float = 1.0 } } });
    try testing.expect(!nan_ne.ok);
    try testing.expectEqual(@as(usize, 0), nan_ne.mism);
    try testing.expect(!evalOn(&state, .{ .eq = .{ .path = "nan", .value = .{ .float = 1.0 } } }).ok);
    try testing.expect(!evalOn(&state, .{ .lt = .{ .path = "nan", .value = .{ .float = 1.0 } } }).ok);

    // Orderings across int and float, and within text and bool.
    try testing.expect(evalOn(&state, .{ .lt = .{ .path = "i", .value = .{ .float = 3.5 } } }).ok);
    try testing.expect(!evalOn(&state, .{ .lt = .{ .path = "f", .value = .{ .int = 3 } } }).ok);
    try testing.expect(evalOn(&state, .{ .lte = .{ .path = "i", .value = .{ .int = 3 } } }).ok);
    try testing.expect(!evalOn(&state, .{ .lte = .{ .path = "i", .value = .{ .int = 2 } } }).ok);
    try testing.expect(evalOn(&state, .{ .gt = .{ .path = "f", .value = .{ .int = 3 } } }).ok);
    try testing.expect(!evalOn(&state, .{ .gt = .{ .path = "i", .value = .{ .int = 3 } } }).ok);
    try testing.expect(evalOn(&state, .{ .gte = .{ .path = "i", .value = .{ .int = 3 } } }).ok);
    try testing.expect(!evalOn(&state, .{ .gte = .{ .path = "i", .value = .{ .int = 4 } } }).ok);
    try testing.expect(evalOn(&state, .{ .lt = .{ .path = "s", .value = .{ .string = "b" } } }).ok);
    try testing.expect(!evalOn(&state, .{ .lt = .{ .path = "b", .value = .{ .bool = true } } }).ok);
    const ord_cross = evalOn(&state, .{ .lt = .{ .path = "s", .value = .{ .int = 5 } } });
    try testing.expect(!ord_cross.ok);
    try testing.expectEqual(@as(usize, 1), ord_cross.mism);

    // contains: text needs a text literal; a set needs a member of the same tag.
    try testing.expect(evalOn(&state, .{ .contains = .{ .path = "s", .value = .{ .string = "b" } } }).ok);
    try testing.expect(evalOn(&state, .{ .contains = .{ .path = "st", .value = .{ .string = "x" } } }).ok);
    try testing.expect(!evalOn(&state, .{ .contains = .{ .path = "st", .value = .{ .string = "z" } } }).ok);
    // A set holds the text "1" as a member; the integer 1 is a different member.
    try testing.expect(!evalOn(&state, .{ .contains = .{ .path = "st", .value = .{ .int = 1 } } }).ok);
    const cont_mism = evalOn(&state, .{ .contains = .{ .path = "s", .value = .{ .int = 1 } } });
    try testing.expect(!cont_mism.ok);
    try testing.expectEqual(@as(usize, 1), cont_mism.mism);

    // prefix: text only.
    try testing.expect(evalOn(&state, .{ .prefix = .{ .path = "s", .value = .{ .string = "ab" } } }).ok);
    try testing.expect(!evalOn(&state, .{ .prefix = .{ .path = "s", .value = .{ .string = "b" } } }).ok);
    const pre_mism = evalOn(&state, .{ .prefix = .{ .path = "i", .value = .{ .string = "3" } } });
    try testing.expect(!pre_mism.ok);
    try testing.expectEqual(@as(usize, 1), pre_mism.mism);
}

test "a missing path matches no comparison, and only missing and not match it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const state = try richDoc(arena_state.allocator());
    const absent_lit: Value = .{ .int = 0 };
    inline for (.{ "eq", "ne", "lt", "lte", "gt", "gte" }) |name| {
        const pred = @unionInit(Predicate, name, .{ .path = "absent", .value = absent_lit });
        const r = evalOn(&state, pred);
        try testing.expect(!r.ok);
        // A missing field is not a type mismatch: there is no type to mismatch.
        try testing.expectEqual(@as(usize, 0), r.mism);
    }
    try testing.expect(!evalOn(&state, .{ .in = .{ .path = "absent", .values = &.{.{ .int = 0 }} } }).ok);
    try testing.expect(!evalOn(&state, .{ .contains = .{ .path = "absent", .value = .{ .string = "" } } }).ok);
    try testing.expect(evalOn(&state, .{ .missing = "absent" }).ok);
    try testing.expect(!evalOn(&state, .{ .exists = "absent" }).ok);
    // `not_` is the complement, and that is where a missing field does match.
    try testing.expect(evalOn(&state, .{ .not_ = &.{ .eq = .{ .path = "absent", .value = absent_lit } } }).ok);
}

test "exists is true for a present null, and for an object; eq on an object is a mismatch" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const state = try richDoc(arena_state.allocator());
    try testing.expect(evalOn(&state, .{ .exists = "n" }).ok);
    try testing.expect(!evalOn(&state, .{ .missing = "n" }).ok);
    try testing.expect(evalOn(&state, .{ .exists = "o" }).ok);
    try testing.expect(evalOn(&state, .{ .exists = "o.k" }).ok);
    const obj = evalOn(&state, .{ .eq = .{ .path = "o", .value = .{ .int = 1 } } });
    try testing.expect(!obj.ok);
    try testing.expectEqual(@as(usize, 1), obj.mism);
}

test "a prefix collision: the scalar at the shorter path is shadowed in the view" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const state = try richDoc(arena_state.allocator());
    // "dup" holds 7 and "dup.deep" holds 8. The view shows an object, so the
    // scalar 7 is NOT visible to a predicate: it would contradict the view.
    try testing.expect(!evalOn(&state, .{ .eq = .{ .path = "dup", .value = .{ .int = 7 } } }).ok);
    try testing.expect(evalOn(&state, .{ .eq = .{ .path = "dup.deep", .value = .{ .int = 8 } } }).ok);
    try testing.expect(evalOn(&state, .{ .exists = "dup" }).ok);
}

test "in matches any literal of the field's class, and counts a class with none" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const state = try richDoc(arena_state.allocator());
    try testing.expect(evalOn(&state, .{ .in = .{ .path = "i", .values = &.{ .{ .int = 1 }, .{ .int = 3 } } } }).ok);
    try testing.expect(evalOn(&state, .{ .in = .{ .path = "i", .values = &.{ .{ .float = 3.0 } } } }).ok);
    try testing.expect(!evalOn(&state, .{ .in = .{ .path = "i", .values = &.{} } }).ok);
    // A text field against a list of ints: no literal shares the class.
    const none = evalOn(&state, .{ .in = .{ .path = "s", .values = &.{ .{ .int = 1 }, .{ .int = 2 } } } });
    try testing.expect(!none.ok);
    try testing.expectEqual(@as(usize, 1), none.mism);
    // A mixed list matches on the literal of the right class.
    try testing.expect(evalOn(&state, .{ .in = .{ .path = "s", .values = &.{ .{ .int = 1 }, .{ .string = "abc" } } } }).ok);
}

test "and, or and not, including the empty lists" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const state = try richDoc(arena_state.allocator());
    const yes: Predicate = .{ .eq = .{ .path = "i", .value = .{ .int = 3 } } };
    const no: Predicate = .{ .eq = .{ .path = "i", .value = .{ .int = 4 } } };
    try testing.expect(evalOn(&state, .{ .and_ = &.{} }).ok);
    try testing.expect(!evalOn(&state, .{ .or_ = &.{} }).ok);
    try testing.expect(evalOn(&state, .{ .and_ = &.{ yes, yes } }).ok);
    try testing.expect(!evalOn(&state, .{ .and_ = &.{ yes, no } }).ok);
    try testing.expect(evalOn(&state, .{ .or_ = &.{ no, yes } }).ok);
    try testing.expect(!evalOn(&state, .{ .or_ = &.{ no, no } }).ok);
    try testing.expect(evalOn(&state, .{ .not_ = &no }).ok);
    try testing.expect(!evalOn(&state, .{ .not_ = &yes }).ok);
}

test "validation refuses what cannot be answered meaningfully" {
    try testing.expectError(error.InvalidPath, validatePredicate(.{ .exists = "" }));
    try testing.expectError(error.InvalidPath, validatePredicate(.{ .eq = .{ .path = "a..b", .value = .{ .int = 1 } } }));
    try testing.expectError(error.InvalidLiteral, validatePredicate(.{ .eq = .{ .path = "a", .value = .{ .float = std.math.nan(f64) } } }));
    try testing.expectError(error.NotOrderable, validatePredicate(.{ .lt = .{ .path = "a", .value = .null } }));
    try testing.expectError(error.NotOrderable, validatePredicate(.{ .gt = .{ .path = "a", .value = .{ .json = "[]" } } }));
    try testing.expectError(error.InvalidLiteral, validatePredicate(.{ .prefix = .{ .path = "a", .value = .{ .int = 1 } } }));
    try validatePredicate(.{ .eq = .{ .path = "a", .value = .null } });
    try validatePredicate(.{ .lt = .{ .path = "a", .value = .{ .bool = false } } });
}

test "order: classes rank, and a document missing the path sorts last in both directions" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Three documents, sorted by their "v" scalar. "m" has no v at all.
    const d1 = [_]Op{setOp(1, "v", .{ .int = 2 })};
    const d2 = [_]Op{setOp(2, "v", .{ .float = 1.5 })};
    const d3 = [_]Op{setOp(3, "other", .{ .int = 9 })};
    const k1 = try sortKeyFor(arena, &d1, "v");
    const k2 = try sortKeyFor(arena, &d2, "v");
    const k3 = try sortKeyFor(arena, &d3, "v");
    const asc: SortCtx = .{ .desc = false, .ordered = true };
    const desc: SortCtx = .{ .desc = true, .ordered = true };
    const r1: DocRef = .{ .partition = "", .collection = "c", .doc = "x" };
    const r2: DocRef = .{ .partition = "", .collection = "c", .doc = "y" };
    const r3: DocRef = .{ .partition = "", .collection = "c", .doc = "m" };
    const m1: Match = .{ .ref = r1, .deleted = false, .key = k1 };
    const m2: Match = .{ .ref = r2, .deleted = false, .key = k2 };
    const m3: Match = .{ .ref = r3, .deleted = false, .key = k3 };

    try testing.expectEqual(Order.gt, cmpMatch(asc, m3, m2)); // missing after present
    try testing.expectEqual(Order.gt, cmpMatch(asc, m3, m1));
    try testing.expectEqual(Order.gt, cmpMatch(desc, m3, m2)); // missing STILL last
    try testing.expectEqual(Order.gt, cmpMatch(desc, m3, m1));
    try testing.expectEqual(Order.lt, cmpMatch(asc, m2, m1)); // 1.5 before 2
    try testing.expectEqual(Order.gt, cmpMatch(desc, m2, m1)); // reversed
}

fn sortKeyFor(arena: Allocator, ops: []const Op, path: []const u8) !?Value {
    const state = try crdt.fold(arena, arena, ops, "", "c", "d");
    return switch (lookup(&state, path)) {
        .scalar => |v| try v.dupe(arena),
        else => null,
    };
}

test "parsing: every operator round-trips into the tree it names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const q = try parseQuery(arena,
        \\{"collection":"vitals","partition":"acme.ward4","deep":true,
        \\ "where":{"and":[{"gt":["temp",38]},{"eq":["ward","4"]},
        \\   {"or":[{"in":["status",["a",1,null]]},{"prefix":["name","Jo"]},
        \\           {"contains":["tags","x"]},{"exists":"at"},{"missing":"gone"},
        \\           {"not":{"ne":["temp",40.5]}}]}]},
        \\ "order_by":{"path":"at","dir":"desc"},"limit":20,"offset":3,
        \\ "select":["temp","at"],"include_deleted":true}
    );
    try testing.expectEqualStrings("vitals", q.collection);
    try testing.expectEqualStrings("acme.ward4", q.partition.?);
    try testing.expect(q.partition_deep);
    try testing.expectEqual(@as(usize, 20), q.limit.?);
    try testing.expectEqual(@as(usize, 3), q.offset);
    try testing.expectEqual(Direction.desc, q.order_by.?.dir);
    try testing.expectEqual(@as(usize, 2), q.select.len);
    try testing.expect(q.include_deleted);
    const and_list = q.where.?.and_;
    try testing.expectEqual(@as(usize, 3), and_list.len);
    try testing.expectEqual(Value{ .int = 38 }, and_list[0].gt.value);
    try testing.expectEqualStrings("4", and_list[1].eq.value.string);
    const or_list = and_list[2].or_;
    try testing.expectEqual(@as(usize, 6), or_list.len);
    try testing.expectEqual(@as(usize, 3), or_list[0].in.values.len);
    try testing.expect(or_list[5].not_.ne.value == .float);
}

test "parsing: a bare path, a bare order_by and the defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const q = try parseQuery(arena, "{\"collection\":\"c\",\"order_by\":\"a.b\"}");
    try testing.expectEqualStrings("a.b", q.order_by.?.path);
    try testing.expectEqual(Direction.asc, q.order_by.?.dir);
    try testing.expect(q.where == null);
    try testing.expect(q.limit == null);
    try testing.expectEqual(@as(usize, 0), q.offset);
    try testing.expect(!q.include_deleted);
    try testing.expect(q.partition == null);
}

test "parsing: byte and json literals" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const q = try parseQuery(arena,
        \\{"collection":"c","where":{"and":[{"eq":["sig",{"$b64":"AQI="}]},
        \\ {"eq":["cfg",{"b":1,"a":[2,{"z":null,"y":true}]}]}]}}
    );
    const list = q.where.?.and_;
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 2 }, list[0].eq.value.bytes);
    // Canonical: keys sorted, no whitespace.
    try testing.expectEqualStrings("{\"a\":[2,{\"y\":true,\"z\":null}],\"b\":1}", list[1].eq.value.json);
}

test "malformed queries are refused by name, never turned into a predicate" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.MalformedJson, parseQuery(arena, "{not json"));
    try testing.expectError(error.MalformedQuery, parseQuery(arena, "[]"));
    try testing.expectError(error.MissingCollection, parseQuery(arena, "{}"));
    try testing.expectError(error.InvalidCollection, parseQuery(arena, "{\"collection\":\"a/b\"}"));
    try testing.expectError(error.UnknownKey, parseQuery(arena, "{\"collection\":\"c\",\"sort\":\"a\"}"));
    try testing.expectError(error.UnknownOperator, parseQuery(arena, "{\"collection\":\"c\",\"where\":{\"near\":[\"a\",1]}}"));
    try testing.expectError(error.UnknownOperator, parseQuery(arena, "{\"collection\":\"c\",\"where\":{\"regex\":[\"a\",\"x\"]}}"));
    try testing.expectError(error.MalformedQuery, parseQuery(arena, "{\"collection\":\"c\",\"where\":{}}"));
    try testing.expectError(error.MalformedQuery, parseQuery(arena, "{\"collection\":\"c\",\"where\":{\"eq\":[\"a\"]}}"));
    try testing.expectError(error.MalformedQuery, parseQuery(arena, "{\"collection\":\"c\",\"where\":{\"eq\":[\"a\",1],\"lt\":[\"a\",2]}}"));
    try testing.expectError(error.MalformedQuery, parseQuery(arena, "{\"collection\":\"c\",\"where\":{\"in\":[\"a\",3]}}"));
    try testing.expectError(error.MalformedQuery, parseQuery(arena, "{\"collection\":\"c\",\"where\":{\"and\":{}}}"));
    try testing.expectError(error.InvalidLimit, parseQuery(arena, "{\"collection\":\"c\",\"limit\":-1}"));
    try testing.expectError(error.InvalidLimit, parseQuery(arena, "{\"collection\":\"c\",\"limit\":2.5}"));
    try testing.expectError(error.InvalidOffset, parseQuery(arena, "{\"collection\":\"c\",\"offset\":\"3\"}"));
    try testing.expectError(error.InvalidDirection, parseQuery(arena, "{\"collection\":\"c\",\"order_by\":{\"path\":\"a\",\"dir\":\"up\"}}"));
    try testing.expectError(error.InvalidPath, parseQuery(arena, "{\"collection\":\"c\",\"where\":{\"exists\":\"\"}}"));
    try testing.expectError(error.InvalidPath, parseQuery(arena, "{\"collection\":\"c\",\"where\":{\"exists\":\"a/../b\"}}"));
    try testing.expectError(error.NotOrderable, parseQuery(arena, "{\"collection\":\"c\",\"where\":{\"lt\":[\"a\",null]}}"));
    try testing.expectError(error.InvalidPartition, parseQuery(arena, "{\"collection\":\"c\",\"partition\":\"a..b\"}"));
    try testing.expectError(error.InvalidLiteral, parseQuery(arena, "{\"collection\":\"c\",\"where\":{\"eq\":[\"a\",{\"$b64\":\"!!\"}]}}"));
    // Nesting is bounded, so a hostile query cannot exhaust the stack.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    try deep.appendSlice(testing.allocator, "{\"collection\":\"c\",\"where\":");
    for (0..100) |_| try deep.appendSlice(testing.allocator, "{\"not\":");
    try deep.appendSlice(testing.allocator, "{\"exists\":\"a\"}");
    for (0..100) |_| try deep.append(testing.allocator, '}');
    try deep.append(testing.allocator, '}');
    try testing.expectError(error.MalformedQuery, parseQuery(arena, deep.items));
}

// ───────────────────────────── store-backed tests ─────────────────────────

/// A realm in a throwaway directory under the zig cache, not /tmp. Opened for
/// real: writes go through `Store.write`, so the log, the document index and the
/// change stamp are the production ones.
const TestRealm = struct {
    gpa: Allocator,
    threaded: *std.Io.Threaded,
    io: std.Io,
    tmp: std.testing.TmpDir,
    dir: []const u8,
    store: Store,
    wall: u64 = 1000,

    fn create(gpa: Allocator) !TestRealm {
        const threaded = try gpa.create(std.Io.Threaded);
        threaded.* = .init(gpa, .{});
        const io = threaded.io();
        var tmp = std.testing.tmpDir(.{});
        const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/realm", .{tmp.sub_path[0..]});
        const store = try Store.create(gpa, io, dir, "query-test", 1000, .{ .sync = .never });
        return .{ .gpa = gpa, .threaded = threaded, .io = io, .tmp = tmp, .dir = dir, .store = store };
    }

    fn deinit(self: *TestRealm) void {
        self.store.close();
        self.gpa.free(self.dir);
        self.tmp.cleanup();
        self.threaded.deinit();
        self.gpa.destroy(self.threaded);
    }

    fn put(self: *TestRealm, partition: []const u8, collection: []const u8, doc: []const u8, path: []const u8, v: Value) !void {
        self.wall += 1;
        _ = try self.store.write(.set, partition, collection, doc, path, v, self.wall);
    }

    fn del(self: *TestRealm, partition: []const u8, collection: []const u8, doc: []const u8, path: []const u8) !void {
        self.wall += 1;
        _ = try self.store.write(.del, partition, collection, doc, path, .null, self.wall);
    }

    fn docdel(self: *TestRealm, partition: []const u8, collection: []const u8, doc: []const u8) !void {
        self.wall += 1;
        _ = try self.store.write(.docdel, partition, collection, doc, "", .null, self.wall);
    }
};

/// Rows as a comparable string: partition, collection, doc, deleted, json.
fn rowsText(arena: Allocator, rows: []const Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |r| {
        try out.print(arena, "{s}|{s}|{s}|{}|{s}\n", .{ r.partition, r.collection, r.doc, r.deleted, r.json });
    }
    return out.toOwnedSlice(arena);
}

fn docIdsOf(arena: Allocator, rows: []const Row) ![]const []const u8 {
    const out = try arena.alloc([]const u8, rows.len);
    for (rows, 0..) |r, i| out[i] = r.doc;
    return out;
}

test "the example from the design: ward 4, temperature above 38, newest first" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    const s = &realm.store;
    try realm.put("", "vitals", "p1", "ward", .{ .int = 4 });
    try realm.put("", "vitals", "p1", "temp", .{ .float = 38.6 });
    try realm.put("", "vitals", "p1", "at", .{ .int = 100 });
    try realm.put("", "vitals", "p2", "ward", .{ .int = 4 });
    try realm.put("", "vitals", "p2", "temp", .{ .float = 37.0 });
    try realm.put("", "vitals", "p2", "at", .{ .int = 200 });
    try realm.put("", "vitals", "p3", "ward", .{ .int = 4 });
    try realm.put("", "vitals", "p3", "temp", .{ .int = 39 });
    try realm.put("", "vitals", "p3", "at", .{ .int = 300 });
    try realm.put("", "vitals", "p4", "ward", .{ .int = 5 });
    try realm.put("", "vitals", "p4", "temp", .{ .int = 40 });
    try realm.put("", "vitals", "p4", "at", .{ .int = 400 });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const q = try parseQuery(arena,
        \\{"collection":"vitals","where":{"and":[{"eq":["ward",4]},{"gt":["temp",38]}]},
        \\ "order_by":{"path":"at","dir":"desc"},"select":["temp","at"]}
    );
    const res = try execute(gpa, arena, s, q);
    try testing.expectEqual(@as(usize, 2), res.rows.len);
    try testing.expectEqualStrings("p3", res.rows[0].doc);
    try testing.expectEqualStrings("p1", res.rows[1].doc);
    try testing.expectEqualStrings("{\"at\":300,\"temp\":39}", res.rows[0].json);
    try testing.expectEqualStrings("{\"at\":100,\"temp\":38.6}", res.rows[1].json);
}

test "ordering: missing sorts last in both directions, ties break by doc id" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    try realm.put("", "c", "b", "v", .{ .int = 5 });
    try realm.put("", "c", "a", "v", .{ .int = 5 });
    try realm.put("", "c", "z", "v", .{ .int = 1 });
    try realm.put("", "c", "m", "other", .{ .int = 0 }); // no v at all

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const asc = try execute(gpa, arena, &realm.store, try parseQuery(arena, "{\"collection\":\"c\",\"order_by\":\"v\"}"));
    const ids_asc = try docIdsOf(arena, asc.rows);
    try testing.expectEqualSlices(u8, "z", ids_asc[0]);
    try testing.expectEqualSlices(u8, "a", ids_asc[1]);
    try testing.expectEqualSlices(u8, "b", ids_asc[2]);
    try testing.expectEqualSlices(u8, "m", ids_asc[3]);

    const desc = try execute(gpa, arena, &realm.store, try parseQuery(arena, "{\"collection\":\"c\",\"order_by\":{\"path\":\"v\",\"dir\":\"desc\"}}"));
    const ids_desc = try docIdsOf(arena, desc.rows);
    try testing.expectEqualSlices(u8, "a", ids_desc[0]); // ties ascend by id even descending
    try testing.expectEqualSlices(u8, "b", ids_desc[1]);
    try testing.expectEqualSlices(u8, "z", ids_desc[2]);
    try testing.expectEqualSlices(u8, "m", ids_desc[3]); // missing last, still

    // No order_by: plain (partition, collection, doc) order.
    const plain = try execute(gpa, arena, &realm.store, try parseQuery(arena, "{\"collection\":\"c\"}"));
    const ids_plain = try docIdsOf(arena, plain.rows);
    try testing.expectEqualSlices(u8, "a", ids_plain[0]);
    try testing.expectEqualSlices(u8, "z", ids_plain[3]);
}

test "paging covers every document exactly once, for every page size" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    const n: usize = 23;
    for (0..n) |i| {
        var buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "d{d:0>2}", .{i});
        // Several documents share a value, so ties exercise the tiebreak.
        try realm.put("", "c", id, "v", .{ .int = @intCast(i % 4) });
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full_q = try parseQuery(arena, "{\"collection\":\"c\",\"order_by\":{\"path\":\"v\",\"dir\":\"desc\"}}");
    const full = try execute(gpa, arena, &realm.store, full_q);
    try testing.expectEqual(n, full.matched);
    try testing.expectEqual(n, full.rows.len);

    for ([_]usize{ 1, 2, 5, 7, 23, 50 }) |page| {
        var seen: std.StringHashMapUnmanaged(usize) = .empty;
        var got: std.ArrayList([]const u8) = .empty;
        var off: usize = 0;
        while (off < n) : (off += page) {
            const q = Query{
                .collection = "c",
                .order_by = .{ .path = "v", .dir = .desc },
                .limit = page,
                .offset = off,
            };
            const r = try execute(gpa, arena, &realm.store, q);
            try testing.expectEqual(n, r.matched);
            for (r.rows) |row| {
                const e = try seen.getOrPut(arena, row.doc);
                if (e.found_existing) e.value_ptr.* += 1 else e.value_ptr.* = 1;
                try got.append(arena, row.doc);
            }
        }
        try testing.expectEqual(n, seen.count());
        var it = seen.valueIterator();
        while (it.next()) |c| try testing.expectEqual(@as(usize, 1), c.*);
        // And the concatenated pages are the full ordering, in order.
        const want = try docIdsOf(arena, full.rows);
        try testing.expectEqual(want.len, got.items.len);
        for (want, got.items) |w, g| try testing.expectEqualStrings(w, g);
    }

    // An offset past the end is an empty page, not an error.
    const past = try execute(gpa, arena, &realm.store, .{ .collection = "c", .offset = 999, .limit = 3 });
    try testing.expectEqual(@as(usize, 0), past.rows.len);
    try testing.expectEqual(n, past.matched);
}

test "deleted documents are excluded by default and included under the flag" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    try realm.put("", "c", "live", "v", .{ .int = 1 });
    try realm.put("", "c", "gone", "v", .{ .int = 2 });
    try realm.docdel("", "c", "gone");
    try realm.put("", "c", "emptied", "v", .{ .int = 3 });
    try realm.del("", "c", "emptied", "v"); // all fields deleted, no tombstone

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const def = try execute(gpa, arena, &realm.store, .{ .collection = "c" });
    try testing.expectEqual(@as(usize, 1), def.rows.len);
    try testing.expectEqualStrings("live", def.rows[0].doc);

    const inc = try execute(gpa, arena, &realm.store, .{ .collection = "c", .include_deleted = true });
    try testing.expectEqual(@as(usize, 3), inc.rows.len);
    const text = try rowsText(arena, inc.rows);
    try testing.expect(std.mem.indexOf(u8, text, "|gone|true|{}") != null);
    try testing.expect(std.mem.indexOf(u8, text, "|emptied|false|{}") != null);
    try testing.expect(std.mem.indexOf(u8, text, "|live|false|{\"v\":1}") != null);

    // A predicate still applies to deleted documents: they have no fields.
    const missing_v = try execute(gpa, arena, &realm.store, .{
        .collection = "c",
        .include_deleted = true,
        .where = .{ .missing = "v" },
    });
    try testing.expectEqual(@as(usize, 2), missing_v.rows.len);
}

test "an empty collection, and one holding only deleted documents, both answer empty" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    try realm.put("", "other", "x", "v", .{ .int = 1 });
    try realm.put("", "dead", "x", "v", .{ .int = 1 });
    try realm.docdel("", "dead", "x");

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const none = try execute(gpa, arena, &realm.store, .{ .collection = "never-written", .order_by = .{ .path = "v" } });
    try testing.expectEqual(@as(usize, 0), none.rows.len);
    try testing.expectEqual(@as(usize, 0), none.matched);
    const dead = try execute(gpa, arena, &realm.store, .{ .collection = "dead" });
    try testing.expectEqual(@as(usize, 0), dead.rows.len);
    const dead_inc = try execute(gpa, arena, &realm.store, .{ .collection = "dead", .include_deleted = true });
    try testing.expectEqual(@as(usize, 1), dead_inc.rows.len);
    try testing.expect(dead_inc.rows[0].deleted);
}

test "partitions: exact by default, a subtree with deep, every partition with none" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    try realm.put("acme", "c", "a", "v", .{ .int = 1 });
    try realm.put("acme.clinic", "c", "b", "v", .{ .int = 1 });
    try realm.put("acme-corp", "c", "c", "v", .{ .int = 1 });
    try realm.put("", "c", "d", "v", .{ .int = 1 });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const exact = try execute(gpa, arena, &realm.store, .{ .collection = "c", .partition = "acme" });
    try testing.expectEqual(@as(usize, 1), exact.rows.len);
    const deep = try execute(gpa, arena, &realm.store, .{ .collection = "c", .partition = "acme", .partition_deep = true });
    try testing.expectEqual(@as(usize, 2), deep.rows.len); // acme and acme.clinic, not acme-corp
    const default_only = try execute(gpa, arena, &realm.store, .{ .collection = "c", .partition = "" });
    try testing.expectEqual(@as(usize, 1), default_only.rows.len);
    const everything = try execute(gpa, arena, &realm.store, .{ .collection = "c" });
    try testing.expectEqual(@as(usize, 4), everything.rows.len);
}

test "select keeps a path and everything beneath it, and nothing else" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    try realm.put("", "c", "d", "vitals.bp.sys", .{ .int = 120 });
    try realm.put("", "c", "d", "vitals.bp.dia", .{ .int = 80 });
    try realm.put("", "c", "d", "name", .{ .string = "Ada" });
    try realm.put("", "c", "d", "vitalsx", .{ .int = 1 });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try execute(gpa, arena, &realm.store, .{ .collection = "c", .select = &.{"vitals"} });
    try testing.expectEqualStrings("{\"vitals\":{\"bp\":{\"dia\":80,\"sys\":120}}}", r.rows[0].json);
    const r2 = try execute(gpa, arena, &realm.store, .{ .collection = "c", .select = &.{ "name", "vitals.bp.sys" } });
    try testing.expectEqualStrings("{\"name\":\"Ada\",\"vitals\":{\"bp\":{\"sys\":120}}}", r2.rows[0].json);
}

test "a set and a counter are queryable: contains on a set, eq and lt on a counter" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    realm.wall += 1;
    _ = try realm.store.write(.sadd, "", "c", "d1", "tags", .{ .string = "triage" }, realm.wall);
    _ = try realm.store.write(.inc, "", "c", "d1", "count", .{ .int = 2 }, realm.wall);
    _ = try realm.store.write(.inc, "", "c", "d1", "count", .{ .int = 3 }, realm.wall);
    _ = try realm.store.write(.sadd, "", "c", "d2", "tags", .{ .string = "ward" }, realm.wall);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try execute(gpa, arena, &realm.store, .{ .collection = "c", .where = .{ .contains = .{ .path = "tags", .value = .{ .string = "triage" } } } });
    try testing.expectEqual(@as(usize, 1), r.rows.len);
    try testing.expectEqualStrings("d1", r.rows[0].doc);
    const r2 = try execute(gpa, arena, &realm.store, .{ .collection = "c", .where = .{ .eq = .{ .path = "count", .value = .{ .int = 5 } } } });
    try testing.expectEqual(@as(usize, 1), r2.rows.len);
    // A set compared as a scalar is a mismatch, visible in the stats.
    const r3 = try execute(gpa, arena, &realm.store, .{ .collection = "c", .where = .{ .eq = .{ .path = "tags", .value = .{ .string = "triage" } } } });
    try testing.expectEqual(@as(usize, 0), r3.rows.len);
    try testing.expect(r3.stats.type_mismatches >= 2);
}

test "type mismatches are counted, not silent" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    try realm.put("", "c", "a", "v", .{ .int = 4 });
    try realm.put("", "c", "b", "v", .{ .string = "4" });
    try realm.put("", "c", "x", "v", .{ .bool = true });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try execute(gpa, arena, &realm.store, .{ .collection = "c", .where = .{ .lt = .{ .path = "v", .value = .{ .int = 5 } } } });
    try testing.expectEqual(@as(usize, 1), r.rows.len);
    try testing.expectEqualStrings("a", r.rows[0].doc);
    try testing.expectEqual(@as(usize, 2), r.stats.type_mismatches);
}

// ── the catalog, and the rule that an index never changes an answer ──

test "a catalog sees a write made after it was built" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    try realm.put("", "c", "a", "v", .{ .int = 1 });

    var cat = Catalog.init(gpa);
    defer cat.deinit();
    try cat.ensureIndex(&realm.store, "v");

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const q: Query = .{ .collection = "c", .where = .{ .eq = .{ .path = "v", .value = .{ .int = 2 } } } };
    try testing.expectEqual(@as(usize, 0), (try cat.execute(arena, &realm.store, q)).rows.len);

    try realm.put("", "c", "b", "v", .{ .int = 2 });
    try testing.expectEqual(@as(usize, 1), (try cat.execute(arena, &realm.store, q)).rows.len);

    try realm.put("", "c", "b", "v", .{ .int = 9 }); // overwrite: no longer 2
    try testing.expectEqual(@as(usize, 0), (try cat.execute(arena, &realm.store, q)).rows.len);
}

/// Random documents with fields of every class, some missing, some deleted.
fn populateRandom(realm: *TestRealm, rng: std.Random, n_docs: usize) !void {
    const words = [_][]const u8{ "alpha", "beta", "gamma", "delta", "al", "b", "" };
    for (0..n_docs) |i| {
        var buf: [16]u8 = undefined;
        const doc = try std.fmt.bufPrint(&buf, "d{d:0>4}", .{i});
        const partition: []const u8 = if (rng.boolean()) "" else "ward.a";
        const fields = 1 + rng.uintLessThan(usize, 3);
        for (0..fields) |_| {
            const path: []const u8 = if (rng.boolean()) "score" else "name";
            const v: Value = switch (rng.uintLessThan(u8, 9)) {
                0, 1 => .{ .int = @as(i64, rng.intRangeAtMost(i32, -5, 5)) },
                2 => .{ .float = @as(f64, @floatFromInt(rng.intRangeAtMost(i32, -10, 10))) / 2.0 },
                3 => .{ .string = words[rng.uintLessThan(usize, words.len)] },
                4 => .{ .bool = rng.boolean() },
                5 => .null,
                6 => .{ .float = 1e15 + @as(f64, @floatFromInt(rng.intRangeAtMost(i32, 0, 3))) },
                else => .{ .int = 9007199254740993 - @as(i64, rng.intRangeAtMost(i32, 0, 2)) },
            };
            try realm.put(partition, "c", doc, path, v);
        }
        if (rng.uintLessThan(u8, 10) == 0) try realm.docdel(partition, "c", doc);
        if (rng.uintLessThan(u8, 12) == 0) try realm.del(partition, "c", doc, "name");
    }
}

fn randomLiteral(rng: std.Random) Value {
    const words = [_][]const u8{ "alpha", "beta", "al", "b", "zzz" };
    return switch (rng.uintLessThan(u8, 6)) {
        0 => .{ .int = @as(i64, rng.intRangeAtMost(i32, -5, 5)) },
        1 => .{ .float = @as(f64, @floatFromInt(rng.intRangeAtMost(i32, -10, 10))) / 2.0 },
        2 => .{ .string = words[rng.uintLessThan(usize, words.len)] },
        3 => .{ .bool = rng.boolean() },
        4 => .null,
        else => .{ .float = 1e15 + 1.0 },
    };
}

fn randomPredicate(arena: Allocator, rng: std.Random, depth: usize) !Predicate {
    const path: []const u8 = if (rng.boolean()) "score" else "name";
    const k = if (depth >= 2) rng.uintLessThan(u8, 6) else rng.uintLessThan(u8, 13);
    return switch (k) {
        0 => .{ .eq = .{ .path = path, .value = randomLiteral(rng) } },
        1 => .{ .lt = .{ .path = path, .value = randomOrderable(rng) } },
        2 => .{ .lte = .{ .path = path, .value = randomOrderable(rng) } },
        3 => .{ .gt = .{ .path = path, .value = randomOrderable(rng) } },
        4 => .{ .gte = .{ .path = path, .value = randomOrderable(rng) } },
        5 => .{ .ne = .{ .path = path, .value = randomLiteral(rng) } },
        6 => .{ .in = .{ .path = path, .values = try arena.dupe(Value, &.{ randomLiteral(rng), randomLiteral(rng) }) } },
        7 => .{ .exists = path },
        8 => .{ .missing = path },
        9 => .{ .prefix = .{ .path = path, .value = .{ .string = "al" } } },
        10 => blk: {
            const inner = try arena.create(Predicate);
            inner.* = try randomPredicate(arena, rng, depth + 1);
            break :blk .{ .not_ = inner };
        },
        11 => .{ .and_ = try arena.dupe(Predicate, &.{ try randomPredicate(arena, rng, depth + 1), try randomPredicate(arena, rng, depth + 1) }) },
        else => .{ .or_ = try arena.dupe(Predicate, &.{ try randomPredicate(arena, rng, depth + 1), try randomPredicate(arena, rng, depth + 1) }) },
    };
}

fn randomOrderable(rng: std.Random) Value {
    return switch (rng.uintLessThan(u8, 4)) {
        0 => .{ .int = @as(i64, rng.intRangeAtMost(i32, -5, 5)) },
        1 => .{ .float = @as(f64, @floatFromInt(rng.intRangeAtMost(i32, -10, 10))) / 2.0 },
        2 => .{ .string = "beta" },
        else => .{ .int = 9007199254740993 },
    };
}

test "the index never changes an answer: indexed and full-scan agree on random data" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    var prng = std.Random.DefaultPrng.init(0x5eed_1234);
    const rng = prng.random();
    try populateRandom(&realm, rng, 300);

    var cat = Catalog.init(gpa);
    defer cat.deinit();
    try cat.ensureIndex(&realm.store, "score");
    try cat.ensureIndex(&realm.store, "name");

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var checked: usize = 0;
    var nonempty: usize = 0;
    for (0..400) |round| {
        _ = arena_state.reset(.retain_capacity);
        const where = try randomPredicate(arena, rng, 0);
        const q: Query = .{
            .collection = "c",
            .where = where,
            .order_by = if (round % 3 == 0) null else .{ .path = "score", .dir = if (round % 2 == 0) .asc else .desc },
            .include_deleted = round % 5 == 0,
        };
        const scan = try execute(gpa, arena, &realm.store, q);
        const indexed = try cat.execute(arena, &realm.store, q);
        const a = try rowsText(arena, scan.rows);
        const b = try rowsText(arena, indexed.rows);
        if (!std.mem.eql(u8, a, b) or scan.matched != indexed.matched) {
            std.debug.print("disagreement at round {d}\nscan:\n{s}\nindexed:\n{s}\n", .{ round, a, b });
            return error.IndexChangedAnAnswer;
        }
        checked += 1;
        if (scan.rows.len > 0) nonempty += 1;
    }
    try testing.expectEqual(@as(usize, 400), checked);
    // A test that matched nothing would prove nothing.
    try testing.expect(nonempty > 100);
}

test "paging a random collection covers every match exactly once, with and without the index" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    var prng = std.Random.DefaultPrng.init(0xbeef_0042);
    const rng = prng.random();
    try populateRandom(&realm, rng, 200);

    var cat = Catalog.init(gpa);
    defer cat.deinit();
    try cat.ensureIndex(&realm.store, "score");

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const where: Predicate = .{ .gte = .{ .path = "score", .value = .{ .int = -2 } } };
    const base: Query = .{ .collection = "c", .where = where, .order_by = .{ .path = "score", .dir = .desc } };
    const whole = try cat.execute(arena, &realm.store, base);
    const want = try rowsText(arena, whole.rows);
    for ([_]usize{ 1, 3, 16 }) |page| {
        var got: std.ArrayList(u8) = .empty;
        var off: usize = 0;
        while (off < whole.matched) : (off += page) {
            var q = base;
            q.limit = page;
            q.offset = off;
            const indexed = try cat.execute(arena, &realm.store, q);
            const scan = try execute(gpa, arena, &realm.store, q);
            try testing.expectEqualStrings(try rowsText(arena, scan.rows), try rowsText(arena, indexed.rows));
            try got.appendSlice(arena, try rowsText(arena, indexed.rows));
        }
        try testing.expectEqualStrings(want, got.items);
    }
}

test "an index on a path nobody wrote returns nothing, and a bad path is refused" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    try realm.put("", "c", "a", "v", .{ .int = 1 });
    var cat = Catalog.init(gpa);
    defer cat.deinit();
    try cat.ensureIndex(&realm.store, "never");
    try cat.ensureIndex(&realm.store, "never"); // declaring twice is a no-op
    try testing.expectEqual(@as(usize, 1), cat.declared.items.len);
    try testing.expectError(error.InvalidPath, cat.ensureIndex(&realm.store, "a..b"));
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const r = try cat.execute(arena_state.allocator(), &realm.store, .{ .collection = "c", .where = .{ .eq = .{ .path = "never", .value = .{ .int = 1 } } } });
    try testing.expectEqual(@as(usize, 0), r.rows.len);
}

test "a text literal never matches an integer set member" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    _ = try realm.store.write(.sadd, "", "c", "d", "codes", .{ .int = 7 }, 2000);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try execute(gpa, arena, &realm.store, .{ .collection = "c", .where = .{ .contains = .{ .path = "codes", .value = .{ .string = "7" } } } });
    try testing.expectEqual(@as(usize, 0), r.rows.len);
    const r2 = try execute(gpa, arena, &realm.store, .{ .collection = "c", .where = .{ .contains = .{ .path = "codes", .value = .{ .int = 7 } } } });
    try testing.expectEqual(@as(usize, 1), r2.rows.len);
}

test "the planner uses the index for eq and ranges, and not for or" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    try realm.put("", "c", "a", "v", .{ .int = 1 });
    var cat = Catalog.init(gpa);
    defer cat.deinit();
    try cat.ensureIndex(&realm.store, "v");
    try testing.expect(cat.plan(.{ .eq = .{ .path = "v", .value = .{ .int = 1 } } }) != null);
    try testing.expect(cat.plan(.{ .lt = .{ .path = "v", .value = .{ .int = 1 } } }) != null);
    try testing.expect(cat.plan(.{ .eq = .{ .path = "other", .value = .{ .int = 1 } } }) == null);
    try testing.expect(cat.plan(.{ .or_ = &.{.{ .eq = .{ .path = "v", .value = .{ .int = 1 } } }} }) == null);
    // The index range for eq 1 holds exactly the one document with v = 1.
    try testing.expectEqual(@as(usize, 1), cat.plan(.{ .eq = .{ .path = "v", .value = .{ .int = 1 } } }).?.len);
    // And execute actually takes that path, rather than only having a planner.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const q: Query = .{ .collection = "c", .where = .{ .eq = .{ .path = "v", .value = .{ .int = 1 } } } };
    const r = try cat.execute(arena_state.allocator(), &realm.store, q);
    try testing.expectEqual(@as(usize, 1), r.rows.len);
    try testing.expectEqual(@as(usize, 1), cat.index_runs);
    _ = try cat.execute(arena_state.allocator(), &realm.store, .{ .collection = "c" });
    try testing.expectEqual(@as(usize, 1), cat.index_runs);
}

test "rendered rows are strict JSON even with a hyphenated key beside a prefix collision" {
    const gpa = testing.allocator;
    var realm = try TestRealm.create(gpa);
    defer realm.deinit();
    try realm.put("", "c", "d", "a", .{ .int = 1 });
    try realm.put("", "c", "d", "a-x", .{ .int = 2 });
    try realm.put("", "c", "d", "a.b", .{ .int = 3 });
    try realm.put("", "c", "d", "whole", .{ .float = 1.0 });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try execute(gpa, arena, &realm.store, .{ .collection = "c" });
    // A strict parser must accept the row: no duplicate key, no split run.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, r.rows[0].json, .{ .duplicate_field_behavior = .@"error" });
    try testing.expectEqual(@as(i64, 3), parsed.object.get("a").?.object.get("b").?.integer);
    try testing.expectEqual(@as(i64, 2), parsed.object.get("a-x").?.integer);
    // A whole float keeps its float-ness in the rendered view.
    try testing.expect(std.mem.indexOf(u8, r.rows[0].json, "\"whole\":1.0") != null);
}
