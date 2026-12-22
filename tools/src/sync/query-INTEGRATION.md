# query.zig — integration notes

`query.zig` is the embedded query layer for `hkmsync`: predicates, ordering,
paging and projection over the materialised documents of a realm, with an
optional in-memory index. The module's header comment holds the comparison
rules (types are classes, mismatches are counted, missing paths, NaN, ordering
and deleted documents) and the design. This file records what is needed to
wire it in, and what it depends on.

Status: the file compiles and its 29 tests pass standalone
(`zig test src/sync/query.zig`). Nothing outside this file references it yet.

## Files

- `src/sync/query.zig` — new; the whole layer.
- `src/sync/query-INTEGRATION.md` — this note.

## Public API

```zig
pub const QueryError = error{ MalformedJson, MalformedQuery, UnknownOperator,
    UnknownKey, MissingCollection, InvalidCollection, InvalidPartition,
    InvalidPath, InvalidLiteral, NotOrderable, InvalidDirection, InvalidLimit,
    InvalidOffset, IndexUnavailable, ValueTooLongToRender } || Allocator.Error;

pub const Class = enum(u8) { null_, boolean, number, text, binary, json };
pub fn classOf(v: Value) Class;
pub fn compare(a: Value, b: Value) ?std.math.Order;      // null = no order
pub fn totalOrder(a: Value, b: Value) std.math.Order;    // sorting and index
pub fn cmpIntFloat(i: i64, f: f64) ?std.math.Order;      // exact

pub const Lookup = union(enum) { absent, scalar: Value, object, set: ... };
pub fn lookup(state: *const DocState, path: []const u8) Lookup;

pub const Stats = struct { type_mismatches: usize = 0 };
pub const Predicate = union(enum) {
    eq, ne, lt, lte, gt, gte: Cmp,     // Cmp = { path, value: Value }
    contains, prefix: Cmp,
    exists, missing: []const u8,       // a path
    in: In,                            // In = { path, values: []const Value }
    and_, or_: []const Predicate,
    not_: *const Predicate,
};
pub fn matches(pred: Predicate, state: *const DocState, stats: *Stats) bool;
pub fn validatePredicate(pred: Predicate) QueryError!void;

pub const Query = struct {
    collection: []const u8,
    partition: ?[]const u8 = null,
    partition_deep: bool = false,
    where: ?Predicate = null,
    order_by: ?OrderBy = null,        // OrderBy = { path, dir: asc|desc }
    limit: ?usize = null,
    offset: usize = 0,
    select: []const []const u8 = &.{},
    include_deleted: bool = false,
};
pub fn validateQuery(q: Query) QueryError!void;

pub const Row = struct { partition, collection, doc: []const u8, deleted: bool, json: []const u8 };
pub const Result = struct { rows: []const Row, matched: usize, stats: Stats };

// Scan: folds each candidate document from the store. Retains nothing.
pub fn execute(gpa: Allocator, arena: Allocator, store: *Store, q: Query) QueryError!Result;

// Catalog: a snapshot of every document, plus optional per-path indexes.
pub const Catalog = struct {
    pub fn init(gpa: Allocator) Catalog;
    pub fn deinit(self: *Catalog) void;
    pub fn ensureIndex(self: *Catalog, store: *Store, path: []const u8) QueryError!void;
    pub fn refresh(self: *Catalog, store: *Store) QueryError!void;
    pub fn execute(self: *Catalog, arena: Allocator, store: *Store, q: Query) QueryError!Result;
    pub fn documentCount(self: *const Catalog) usize;
    pub fn indexEntryCount(self: *const Catalog) usize;
};

pub fn parseQuery(arena: Allocator, text: []const u8) QueryError!Query;  // JSON wire form
pub fn parseLiteral(arena: Allocator, v: std.json.Value) QueryError!Value;
```

Every returned slice is allocated in the caller's `arena`. A `Row` owns its
JSON text, so a result does not borrow the store or the catalog. `execute`'s
`gpa` is per-document scratch and is freed as it goes; pass a general-purpose
allocator, not the result arena.

## Wire form (for the HTTP bridge or an SDK)

```json
{"collection":"vitals","partition":"acme.ward4","deep":false,
 "where":{"and":[{"gt":["temp",38]},{"eq":["ward",4]}]},
 "order_by":{"path":"at","dir":"desc"},"limit":20,"offset":0,
 "select":["temp","at"],"include_deleted":false}
```

Predicates: `eq ne lt lte gt gte contains prefix` take `[path, literal]`;
`in` takes `[path, [literals]]`; `exists` and `missing` take a path string;
`and` and `or` take an array; `not` takes one predicate. A predicate object has
exactly one key. Literal `{"$b64":"..."}` is bytes. Any other object or array
is a canonical json leaf.

Errors are named, never silently true or false: an unknown operator is
`UnknownOperator`, an unknown top-level key is `UnknownKey`, and so on. The
bridge should map `QueryError` to a 4xx with the error name as the code.

## Changes I need in files I do not own

These are NOT made. Each is needed for a cleaner seam than the one used today.

1. **`store.zig`: a public way to make the document index current.** Today
   `query.zig` calls `store.document(gpa, "", "", "")` to force `ensureIndex`
   (private) to run, then checks `store.index_dirty`. It works because
   `document` calls `ensureIndex` first, but the reason is not in the name.
   Requested: `pub fn ensureIndex(self: *Store) void` (or `indexReady() !void`).
   Then `ensureReady` in `query.zig` becomes one honest line.

2. **`store.zig`: a public iterator over document keys and their log indices.**
   `query.zig` reads `store.doc_index` (a public field) and splits its keys on
   NUL, the same way `store.zig`'s private `splitKey` does. If the key format
   changes, the query layer silently mis-groups. Requested:
   `pub fn documentEntries(self) Iterator` yielding `{partition, collection,
   doc, log_indices}`, so the key format stays private to `store.zig`.

3. **`root.zig`: export the module.** Add `pub const query = @import("query.zig");`
   and `_ = query;` in the test aggregator. Zig only analyses a file that is
   referenced, so without the `_ =` line `zig build test` does not run the 29
   tests. (This is the same trap the root.zig comment describes.)

4. **`src/tests.zig` / `build.zig`**: if the engine's test step lists modules
   explicitly, add `query.zig` there.

5. **`crdt.zig` doc comment, and the spec in `docs/hkm-sync.md`** — DONE. The
   comment said a concurrent `sadd`/`srem` of the same member "ADD wins" on an
   exact tie. The code (`applyInOrder`) is order-based: the later op in the
   total merge order wins, whatever its kind, and an exact tie cannot happen
   because `(hlc, device, dev_seq)` is a total order. Both the comment and the
   four documents that repeated it now say that, and a mirror test with the
   device ids swapped pins it.

6. **`value.zig` now returns `error.ValueTooLongToRender` from `appendJson`.**
   That error reaches query callers, so it is in `QueryError`. Nothing to
   change; noted so nobody is surprised.

7. **Command wiring (`commands/sync.zig`)**: a `hkm sync query --collection C
   --where '<json>'` would read a `parseQuery` input. Not added.

## Semantics a caller must know

- **A `Catalog` snapshot holds every document in the store.** Memory is roughly
  the folded state of the whole realm, plus the indexes. See the measurements
  below. Use `execute` (the scan) when the realm is large or writes are frequent.
- **A `Catalog` is rebuilt when the store's change stamp moves** (any accepted
  write, remote apply, or compaction, judged by `change_generation`, entry count
  and last sequence). Under a write-heavy load every query rebuilds it, which
  is slower than the scan. The catalog is for read-heavy use.
- **Results from a catalog query are self-contained**, so they survive a
  rebuild. Holding a `Catalog`'s internal `Snap` pointers across a write does not.
- **Indexes are declared, not discovered.** A predicate on an undeclared path
  scans the snapshot. Only top-level `eq`, `lt`, `lte`, `gt`, `gte` and conjuncts
  of a top-level `and` use an index. `in`, `or`, `not`, `ne`, `contains`,
  `prefix`, `exists` and `missing` do not.
- **`Stats.type_mismatches` depends on the path taken.** An indexed query does
  not evaluate documents outside the index range, so its count is lower. The
  rows and `matched` are identical. Compare rows, not stats.
- **Partition filters are exact by default.** `partition: "acme"` does not match
  `acme-corp`, and with `deep` it matches `acme.clinic` but not `acme-corp`.
- **`select` keeps a path and everything beneath it.** On a prefix collision the
  view's rule holds (the deeper path wins), so a selected scalar that is
  shadowed does not appear.

## Measurements

Release build (`zig test -O ReleaseFast`), `smp_allocator`, 5,000 documents,
20,000 ops (2.1 MB log), one machine, 20 iterations per query:

| query | full scan | catalog (indexed) | rows agree |
|---|---|---|---|
| `score = 42` (45 matches) | 1.99 ms | 0.031 ms | yes |
| `40 <= score < 45`, top 20 by `temp` (242 matches) | 2.11 ms | 0.243 ms | yes |

- Catalog build, which folds every document once: 2.9 ms.
- Snapshot memory: 4.15 MB arena capacity, about 830 bytes per document. This
  is the dominant cost. It is the folded state (field keys, values, the map
  overhead), not the index.
- Index memory: 32 bytes per document per declared path (`@sizeOf(Entry)`:
  a 24-byte `Value` plus a u32, padded). 5,000 documents give 160 KB per index.

Not measured: the 500k-op envelope from the brief, and the cost of a catalog
rebuild after a write under load.

## What I did not verify

- Nothing has run through the HTTP bridge or an SDK. The wire form is tested
  only by the parser's own unit tests.
- The catalog is not thread-safe.
- Encrypted realms, compaction, and the `index_dirty` recovery path are not
  exercised by these tests.
- The 500k-op envelope was not measured. The benchmark ran at 20k ops.
- The parser has not been fuzzed.
