# seq integration: lins and ldel, the fold arm, and the other exhaustive switches

This file is the exact integration for `src/sync/seq.zig`. It was applied to a
scratch copy of `src/sync/` (not to the repo) and the suite was run there:

- `zig test root.zig` in the scratch copy: **All 204 tests passed.** That is 187
  existing tests, plus 16 in `seq.zig`, plus one fold-level test added to
  `crdt.zig` (below). Running `seq.zig` on its own reports 38 because it also runs
  the 22 tests of the `hlc`, `ids` and `value` modules it imports.
- Every `old` snippet below matched exactly once in the copy; the copy is what the
  snippets were taken from, so they are exact.

Nothing in the repo under `src/sync/` other than `seq.zig` and this file was changed.

## What the sequence needs from the rest of the engine

A sequence op is an ordinary `op.Op`. Its element id is the op id `(device, dev_seq)`
that the engine already mints. Its origins live in the payload, not in the header:

- `lins`: `value = .bytes`, laid out by `seq.encodeInsert` (flags, left id, right id,
  element tag, element bytes). `path` names the list.
- `ldel`: `value = .bytes`, laid out by `seq.encodeDelete` (the target id, 16 bytes).

A WRITER must choose the origins from the list as it currently stands. Use
`Sequence.originsAt(allocator, index)` on a `Sequence` built from the same ops; that is
the Fugue rule's input (see the header of seq.zig). A writer that picks origins from
anything else creates elements other replicas place differently.

## Snippets

### `src/sync/op.zig`

**1. Import the payload codec. seq.zig does not import op.zig, so there is no cycle.**

Before:

```zig
const value_mod = @import("value.zig");
```

After:

```zig
const value_mod = @import("value.zig");
const seq_mod = @import("seq.zig");
```

**2. Two kinds. Numbers 7 and 8 continue the byte the wire already carries.**

Before:

```zig
    /// Tombstone for the whole document.
    docdel = 6,
```

After:

```zig
    /// Tombstone for the whole document.
    docdel = 6,
    /// Insert one element into the sequence at `path`. The value is `.bytes`:
    /// the element's left and right origins, then the element (see seq.zig).
    lins = 7,
    /// Tombstone for one sequence element. The value is `.bytes`: its id.
    ldel = 8,
```

**3. The decoder accepts the new kinds. An OLDER reader refuses them as UnknownKind rather than guessing; see the rollout section.**

Before:

```zig
            1...6 => @enumFromInt(b),
```

After:

```zig
            1...8 => @enumFromInt(b),
```

**4. The name switch is exhaustive, so both arms are required. `Kind.parse` derives from it, so `hkm sync log` and the JSON view need nothing more.**

Before:

```zig
            .docdel => "docdel",
        };
```

After:

```zig
            .docdel => "docdel",
            .lins => "lins",
            .ldel => "ldel",
        };
```

**5. A sequence op addresses a sequence by path, so a path is required, exactly as for a register or a set.**

Before:

```zig
            .set, .del, .inc, .sadd, .srem => if (self.path.len == 0) return error.PathRequired,
```

After:

```zig
            .set, .del, .inc, .sadd, .srem, .lins, .ldel => if (self.path.len == 0) return error.PathRequired,
```

**6. The payload is decoded here, once, on the way in. A malformed payload refused at append never reaches the log; accepted, it would fail on every replay forever.**

Before:

```zig
            .set => {},
        }
```

After:

```zig
            .set => {},
            // The payload is decoded here, once, on the way in. A malformed one
            // would otherwise surface on every replay of the log, forever.
            .lins => switch (self.value) {
                .bytes => |b| _ = seq_mod.decodeInsert(b) catch return error.SequencePayloadMalformed,
                else => return error.SequencePayloadMalformed,
            },
            .ldel => switch (self.value) {
                .bytes => |b| _ = seq_mod.decodeDelete(b) catch return error.SequencePayloadMalformed,
                else => return error.SequencePayloadMalformed,
            },
        }
```

**7. The new refusal, named.**

Before:

```zig
    TombstoneCarriesValue,
    ValueTooLarge,
}
```

After:

```zig
    TombstoneCarriesValue,
    ValueTooLarge,
    SequencePayloadMalformed,
}
```

### `src/sync/crdt.zig`

**8. Import the sequence module for the fold arm and the Field variant.**

Before:

```zig
const value_mod = @import("value.zig");
```

After:

```zig
const value_mod = @import("value.zig");
const seq_mod = @import("seq.zig");
```

**9. A list is a Field variant, like a set. Its newest op decides the field's type, as the header of crdt.zig already says.**

Before:

```zig
    members: std.StringArrayHashMapUnmanaged(Value),
};
```

After:

```zig
    members: std.StringArrayHashMapUnmanaged(Value),
    /// Elements in document order, tombstones kept for their origins.
    sequence: seq_mod.Sequence,
};
```

**10. The fold arm. `applySequence` below does the work.**

Before:

```zig
            },
        }
    }

    fn put(self: *DocState, path: []const u8, f: Field) !void {
```

After:

```zig
            },
            .lins, .ldel => return self.applySequence(o),
        }
    }

    /// A sequence op. Folded in merge order like every other kind; the list
    /// lives in the field and is put back after each op.
    fn applySequence(self: *DocState, o: Op) !void {
        const item: seq_mod.Item = .{
            .device = o.device,
            .dev_seq = o.dev_seq,
            .hlc = o.hlc,
            .body = switch (o.kind) {
                .lins => .{ .insert = try seq_mod.decodeInsert(o.value.bytes) },
                .ldel => .{ .delete = try seq_mod.decodeDelete(o.value.bytes) },
                else => unreachable,
            },
        };
        const existing: ?seq_mod.Sequence = if (self.fields.get(o.path)) |f| switch (f) {
            .sequence => |s| s,
            else => null,
        } else null;
        // A tombstone for a list this document does not hold has nothing to
        // tombstone; creating an empty list for it would make the field exist.
        if (existing == null and o.kind == .ldel) return;
        var s = existing orelse try seq_mod.Sequence.init(self.arena);
        try s.apply(item);
        try self.put(o.path, .{ .sequence = s });
        if (o.kind == .lins) self.deleted = false;
    }

    fn put(self: *DocState, path: []const u8, f: Field) !void {
```

**11. The `inc` arm switches over the existing Field and is exhaustive. The compiler found this one during integration, not the reading.**

Before:

```zig
                        .members => .{ .int = 0 },
```

After:

```zig
                        .members => .{ .int = 0 },
                        // Same as a set: the list has no arithmetic meaning, so an
                        // increment starts a counter from zero.
                        .sequence => .{ .int = 0 },
```

**12. Rendering. A list renders as a JSON array of its visible values.**

Before:

```zig
        .counter => |c| try c.toValue().appendJson(allocator, out),
```

After:

```zig
        .counter => |c| try c.toValue().appendJson(allocator, out),
        .sequence => |s| try s.appendJson(allocator, out),
```

### `src/sync/store.zig`

**13. Import the sequence module, for the error set.**

Before:

```zig
                    .sadd, .srem => {
```

After:

```zig
                    // Never pruned: an element is an origin for every later element
                    // that names it, and dropping any of them breaks the tree.
                    .lins, .ldel => continue,
                    .sadd, .srem => {
```

**14. `crdt.fold` now returns the sequence errors, so the compaction error set must name them. Without this the build fails, which is the point of an explicit set.**

Before:

```zig
const crdt = @import("crdt.zig");
```

After:

```zig
const crdt = @import("crdt.zig");
const seq_mod = @import("seq.zig");
```

**15. Sequence ops are never pruned. An element is the origin of every later element that names it; dropping one breaks the tree for the rest. Costs log growth; see the notes.**

Before:

```zig
        CompactionWouldChangeState,
        ReadOnlyLog,
    } || std.mem.Allocator.Error || log_mod.OpenError || log_mod.AppendError ||
        Dir.RenameError || Dir.DeleteFileError || op_mod.DecodeError;
```

After:

```zig
        CompactionWouldChangeState,
        ReadOnlyLog,
    } || std.mem.Allocator.Error || log_mod.OpenError || log_mod.AppendError ||
        Dir.RenameError || Dir.DeleteFileError || op_mod.DecodeError ||
        seq_mod.DecodeError || error{SequenceTooLong};
```

### `src/sync/notify.zig`

**16. `KindSet` is `packed struct(u8)`. Six flags plus a two-bit pad are eight bits; two new flags need the pad removed, so the byte stays exactly full.**

Before:

```zig
    docdel: bool = false,
    _pad: u2 = 0,
```

After:

```zig
    docdel: bool = false,
    lins: bool = false,
    ldel: bool = false,
```

**17. The exhaustive `with` switch needs the two new kinds.**

Before:

```zig
            .docdel => out.docdel = true,
```

After:

```zig
            .docdel => out.docdel = true,
            .lins => out.lins = true,
            .ldel => out.ldel = true,
```

**18. Coalescing unions the sets, so the union must carry the new flags or a burst of sequence ops reports as empty.**

Before:

```zig
            .docdel = self.docdel or other.docdel,
```

After:

```zig
            .docdel = self.docdel or other.docdel,
            .lins = self.lins or other.lins,
            .ldel = self.ldel or other.ldel,
```

**19. `isEmpty` must see the new flags, or a set holding only a sequence op reads as no change.**

Before:

```zig
self.srem or self.docdel);
```

After:

```zig
self.srem or self.docdel or self.lins or self.ldel);
```

**20. The JSON summary lists every kind, so a receiver sees sequence changes.**

Before:

```zig
            .{ "docdel", self.kinds.docdel },
```

After:

```zig
            .{ "docdel", self.kinds.docdel },
            .{ "lins", self.kinds.lins },
            .{ "ldel", self.kinds.ldel },
```

### `src/sync/root.zig`

**21. Export the module, so callers reach it through the one import the rest of the tool uses.**

Before:

```zig
pub const crdt = @import("crdt.zig");
```

After:

```zig
pub const crdt = @import("crdt.zig");
pub const seq = @import("seq.zig");
```

**22. Reference it in the aggregator. Zig analyses a file only when something references it, and this is the trap the comment in root.zig already describes.**

Before:

```zig
    _ = crdt;
```

After:

```zig
    _ = crdt;
    _ = seq;
```

### `src/sync/crdt.zig`: suggested test (added in the scratch copy, passes)

Append to `crdt.zig`. It goes through `crdt.fold`, the path the store uses, and checks
both the insert and the tombstone:

```zig
test "two offline list inserts at one position fold to one list through crdt.fold" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const x: seq_mod.Id = .{ .device = .{ .raw = 1 }, .seq = 1 };
    const y: seq_mod.Id = .{ .device = .{ .raw = 1 }, .seq = 2 };
    const payloads = [_]struct { ins: seq_mod.Item.Insert, device: u64, seq: u64, wall: u64 }{
        .{ .ins = .{ .left = null, .right = null, .value = .{ .string = "x" } }, .device = 1, .seq = 1, .wall = 100 },
        .{ .ins = .{ .left = x, .right = null, .value = .{ .string = "y" } }, .device = 1, .seq = 2, .wall = 101 },
        .{ .ins = .{ .left = x, .right = y, .value = .{ .string = "a" } }, .device = 2, .seq = 1, .wall = 200 },
        .{ .ins = .{ .left = x, .right = y, .value = .{ .string = "b" } }, .device = 3, .seq = 1, .wall = 200 },
    };
    var ops: std.ArrayList(Op) = .empty;
    for (payloads) |p| {
        var buf: std.ArrayList(u8) = .empty;
        try seq_mod.encodeInsert(a, p.ins, &buf);
        try ops.append(a, .{
            .device = .{ .raw = p.device },
            .dev_seq = p.seq,
            .hlc = .{ .wall = p.wall, .counter = 0 },
            .kind = .lins,
            .collection = "lists",
            .doc = "d1",
            .path = "items",
            .value = .{ .bytes = buf.items },
        });
    }
    var state = try fold(a, a, ops.items, "", "lists", "d1");
    var out: std.ArrayList(u8) = .empty;
    try renderJson(a, &state, &out);
    try std.testing.expectEqualStrings("{\"items\":[\"x\",\"a\",\"b\",\"y\"]}", out.items);

    var del_buf: std.ArrayList(u8) = .empty;
    try seq_mod.encodeDelete(a, x, &del_buf);
    try ops.append(a, .{
        .device = .{ .raw = 9 },
        .dev_seq = 1,
        .hlc = .{ .wall = 300, .counter = 0 },
        .kind = .ldel,
        .collection = "lists",
        .doc = "d1",
        .path = "items",
        .value = .{ .bytes = del_buf.items },
    });
    var state2 = try fold(a, a, ops.items, "", "lists", "d1");
    out.clearRetainingCapacity();
    try renderJson(a, &state2, &out);
    try std.testing.expectEqualStrings("{\"items\":[\"a\",\"b\",\"y\"]}", out.items);
}
```

## Rollout and consequences (read before applying)

- **Mixed fleets refuse the new records.** `lins` and `ldel` are new kinds inside
  `format_version` 1. A reader built without this change meets kind 7 or 8 and
  refuses the record with `UnknownKind`. That is the designed refusal for an unknown
  kind, not a guess, but it means an older replica cannot sync a log that contains
  a sequence op. Ship readers everywhere before any writer emits `lins`/`ldel`, or
  gate the writer. Whether to bump `format_version` instead is your call; I did not
  make it.
- **Sequence logs never shrink.** The prune arm keeps every `lins`/`ldel`. Pruning an
  element breaks the tree for every element that names it as an origin, and no
  per-sequence compaction is designed here. Logs with lists grow without bound until
  one is.
- **A `set` on a list path replaces the list.** A field's type is decided by its
  newest op, the same rule sets follow. The old elements stay in the log, but the
  view starts again, and later inserts that name them are skipped (counted in
  `Sequence.unresolved`, which nothing currently reports).
- **No CLI verb.** `commands/sync.zig` has `set`/`inc`/`add`/`rm`/del verbs and no
  list verb. Adding one is a writer feature and needs the origin computation above.
- **Not verified:** nothing here has run against a real replica, server or client, a
  real log file, or the HTTP/WebSocket paths. The scratch suite is unit-level plus
  one fold-level test.
