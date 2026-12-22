# Blob (attachment) integration — what the files I do not own must do

`src/sync/blob.zig` is self-contained and passes its own tests
(`zig test src/sync/blob.zig`). Nothing references it yet. The snippets below
are the wiring for files I was not allowed to edit. They are sketches against
the code I read. I did not compile them, because compiling them means editing
the files they belong to.

Rulings are recorded in `src/sync/INTEGRATION-DECISIONS.md`. This note carries
them into code.

## 0. Rulings, and what each one requires

**D1 — two transfer paths, chosen by `Blobs.transferMode`.**
Replicas hold per-replica keys (a passphrase is stretched against a per-file
salt, by design), so the sender and receiver often do not share a key. Two paths:

* `passthrough` — same key id on both ends, or both cleartext. The sender's
  stored frames go out as they are (`readStored`), the receiver checks them
  (`Receive.write`). The relay never holds the key and cannot read what it
  carries. This is the property worth keeping.
* `reseal` — every other case, including a cleartext realm receiving a sealed
  blob. The sender decrypts (`readPlain`) and sends plaintext; the receiver seals
  each frame with its own key as it arrives (`Receive.writePlain`).

The server must not compare key ids itself. It calls
`transferMode(remote_manifest)` and branches on the result. Resume is in the
mode's own units: a `passthrough` resume offset is a STORED offset, a `reseal`
resume offset is a PLAINTEXT offset (always a chunk boundary).

Consequence the operator must know: a `reseal` transfer needs a SENDER that
holds the key. A hub with no key can serve `passthrough` only. Two replicas of
a passphrase realm can exchange through each other; a keyless hub can carry
their attachments only if they share a key file.

**D2 — the server gates every blob verb by partition. Required before the verbs ship.**
A digest is a capability, so the server must do the following.

1. Maintain a reverse index: digest → the set of partitions whose LIVE ops
   reference it. Built and kept current from the same log scan that feeds
   `collect`'s live set.
2. On `blob-stat` and `blob-get`, look up the digest and call
   `blob.visibleTo(connection_scope, referencing_partitions)`. Refuse unless it
   returns true. `visibleTo` uses `scope.covers`, the segment-boundary rule every
   op read already uses: `acme` covers `acme.clinic`, never `acme-corp`.
3. `blob-stat` returns the SAME answer for "not referenced in your scope" and
   "not held here at all": identical bytes, `{"t":"blob","found":false}`. Two
   distinguishable answers are the presence oracle D2 exists to prevent. The
   handler must not return early on the "not held" branch before the scope check,
   or the timing differs too.
4. Roles, under `--require-membership`: a `viewer` may fetch (`blob-stat`,
   `blob-get`); only `editor` and `owner` may put (`blob-put`). Same role table as
   ops. Not optional, and it applies to attachments exactly as to ops.
5. A realm token (empty grant) sees every referenced blob, as it sees every op.

**D3 — rekey: log first, then blobs.** `hkm sync key rotate` does both passes,
log first, and reports the blob pass separately. `Blobs.rekey` is idempotent and
skips files already under the target, so a rerun resumes. A realm whose log
rotated and whose blobs did not is a realm that looks fine until someone opens
an attachment, so the report must not fold the two together.

**D4 — the strict floor, made visible.** Collection needs every unreleased
device and consumer group at the log's last sequence. Visibility is the
requirement: `hkm sync stat` prints `blob_floor` next to the compaction horizon
using `blob.floorStatus`, and a refused collection names the blocking peer
from `blob.Diagnostic`. `hkm sync forget <device>` is the escape hatch, and
`Floor` treats a retired or forgotten peer as `released`, so it does not block.

---

## 1. `src/sync/root.zig` — export and test line

Before:
```zig
pub const store = @import("store.zig");
pub const directory = @import("directory.zig");
```
After:
```zig
pub const store = @import("store.zig");
pub const blob = @import("blob.zig");
pub const directory = @import("directory.zig");
```
Test aggregator, before:
```zig
    _ = store;
    _ = directory;
```
After:
```zig
    _ = store;
    _ = blob;
    _ = directory;
```
Why: `root.zig` only runs tests of files it references. Without `_ = blob;` the
blob tests silently do not run in `zig test src/sync/root.zig`.

## 2. `src/sync/op.zig` / `value.zig` — the reference (not written by me)

A document refers to a blob by digest. Recommended: a new `Value` kind, `blob`,
holding `{digest: 64 lowercase hex, plain_len: u64, content_type: text}`. A
reference is a value, so `set`, `sadd`/`srem` and conflict resolution already
work on it. `Op.validate` must refuse anything that is not a well-formed digest,
because `collect` hex-decodes it as a file name.

The live-digest scan (input to `collect` AND to the D2 reverse index) must visit
EVERY op still in the log: set members, nested values, every kind, superseded
ops included, because compaction has not removed them yet. Missing one is data
loss in the GC case and a scope leak in the D2 case. Build it under the realm
lock, in the same pass as the floor.

## 3. `src/sync/store.zig` — wiring (not written by me)

Constructing the blob store:
```zig
var blobs = try blob.Blobs.init(allocator, io, store.dir, .{
    .key = store.log.encryptionKey(), // null when cleartext
    .realm_id = store.meta.realm_id,  // shared by replicas; NOT the oplog salt
});
defer blobs.deinit();
```

Floor, from the store's own tables. Every device and consumer group goes in,
released when retired or forgotten:
```zig
var peers: std.ArrayList(blob.FloorPeer) = .empty;
defer peers.deinit(allocator);
for (store.devices.items) |d| try peers.append(allocator, .{
    .kind = .device,
    .name = d.id.text(),          // device id as text; borrowed for the call
    .cursor = d.acked,
    .released = d.forgotten,
});
for (store.consumers.items) |c| try peers.append(allocator, .{
    .kind = .consumer,
    .name = c.name,
    .cursor = c.offset,
    .released = c.retired,
});
const floor: blob.Floor = .{ .log_last_seq = store.log.lastSeq(), .peers = peers.items };
```
Assumptions to verify when wiring: `DeviceId` has a text form (`text()` is a
placeholder name; use whatever `ids.zig` exposes), and `store.devices` /
`store.consumers` are the lists `pruneHorizon` and `consumerHorizon` read. A
device the store does not list cannot block collection, and that matches
compaction's behaviour, so the same gap is inherited, not created.

Collection and status:
```zig
var diag: blob.Diagnostic = .{};
const report = blobs.collect(live, floor, nowMs(io), store.default_retention_ms, &diag) catch |e| switch (e) {
    error.FloorBehindLog => {
        // diag.blocker names the peer: print it, do not just say "behind".
        return reportBlocked(diag.blocker.?);
    },
    else => |other| return other,
};

// `hkm sync stat`, next to the compaction horizon:
const st = blob.floorStatus(floor);   // st.blocker, st.lagging, st.log_last_seq
```

`Store.rekey` (store.zig around line 1207): AFTER the log swap (D3), call
`blobs.rekey(new_binding)` where `blobs` was built with the OLD binding.
`Store.compact` needs no change: it passes the derived key, so the blob key does
not move on compaction. The blob AAD does not use the salt, for that reason.

## 4. `src/sync/proto.zig` — the verbs

Before (`ClientMessage`, around proto.zig line 300): see the union there.
After (sketch; payload structs are new):
```zig
pub const ClientMessage = union(enum) {
    // ...existing variants unchanged...
    ping: void,
    /// {"t":"blob-stat","digest":"<64 hex>"}
    /// Answers the manifest, or the SAME "not found" for out-of-scope and absent (D2).
    blob_stat: BlobRef,
    /// {"t":"blob-get","digest":"<64 hex>","offset":N}
    /// STORED bytes at offset N, base64, at most blob.max_range. Passthrough only:
    /// a reseal fetch uses blob-plain, served by a replica that holds the key.
    blob_get: BlobGet,
    /// {"t":"blob-plain","digest":"<64 hex>","offset":N}
    /// PLAINTEXT bytes at plaintext offset N. Only a replica holding the key can
    /// answer. A keyless hub refuses it, loudly, rather than guessing.
    blob_plain: BlobGet,
    /// {"t":"blob-put","digest":...,"plain_len":N,"stored_len":N,"sealed":bool,
    ///  "key_id":"<32 hex>","base_nonce":"<48 hex>","offset":N,"data":"<base64>","last":false}
    /// Drives a `Receive` on the server. The server calls `transferMode` on the
    /// manifest it is given; `offset == 0` opens the part and answers
    /// `{"resume":N}`; `last:true` calls `finish()`.
    blob_put: BlobPut,
};
```
Why: `blob-get` and `blob-plain` are two verbs on purpose. Collapsing them into
one that switches on a flag would let the caller choose plaintext from a
keyless hub, and that choice belongs to the transfer mode, not the request.

Line size: `proto.max_line_len` is 8 MiB. A 64 KiB stored frame base64-encodes to
about 88 KiB, so one line per request fits.

## 5. `src/sync/server.zig` — handlers and gates

For every blob verb, in this order:
1. The token check `pull` uses.
2. **The D2 gate** (§0): reverse-index lookup, `blob.visibleTo`, the role rule,
   and the identical refusal for absent-or-out-of-scope.
3. `blob-stat` on a hit: `Blobs.touch` (currently private; expose it, or the
   handler calls `setTimestamps`). A peer that just confirmed presence is about
   to push the op naming the blob. The touch is the lease that stops `collect`
   racing it.
4. `blob-get` clamps the offset to the stored length and never reads past
   `blob.max_range`. `blob-put` maps `NotAuthentic`, `KeyMismatch` and
   `OffsetMismatch` to a refusal frame, never a dropped connection.

## 6. `src/sync/client.zig` — the fetch loop (not written by me)

After a pull, each digest a pulled op references that `has` reports absent is a
**missing** attachment, not an error. The op is in the log and the bytes are
coming. The mode is the client's decision, taken once from the peer's manifest:
```zig
const remote = try fetchManifest(conn, digest);         // blob-stat
var rx = try blobs.receive(digest, remote);              // receive() takes the mode from transferMode
defer rx.deinit();                                       // keeps the .part on error
var pos = try rx.resumeOffset();                         // STORED in passthrough, PLAINTEXT in reseal
switch (rx.mode) {
    .passthrough => while (pos < rx.manifest.stored_len) {
        const bytes = try fetchStored(conn, digest, pos); // blob-get, <= max_range
        if (bytes.len == 0) return error.PeerStalled;
        try rx.write(pos, bytes);
        pos += bytes.len;
    },
    .reseal => while (pos < rx.manifest.plain_len) {
        const bytes = try fetchPlain(conn, digest, pos);  // blob-plain
        if (bytes.len == 0) return error.PeerStalled;
        try rx.writePlain(pos, bytes);
        pos += bytes.len;
    },
}
try rx.finish();
```
Dying peer: `deinit` keeps the `.part`; the next attempt resumes at the last whole
frame (passthrough) or the last chunk boundary (reseal). A bad frame in
passthrough is cut back and the caller retries another peer. `finish` deletes a
part that does not hash to its name.

Note `receive` no longer refuses a cross-key transfer. It chooses `reseal`.
A caller that wants the old refusal must check `transferMode` itself.

## 7. CLI — `hkm sync` verbs (not written by me)

| Verb | Calls | Why |
|---|---|---|
| `blob put <file>` | `Blobs.put` → prints the digest | the only way a reference is made |
| `blob get <digest> <out>` | `Blobs.readPlain` in a loop | decrypts; the user never sees stored bytes |
| `blob verify [--all]` | `Blobs.verify` | the only integrity check a cleartext realm gets |
| `blob gc [--keep N]` | `Blobs.collect` with the §3 floor and `Diagnostic` | prints the blocking peer on refusal |
| `stat` | `blob.floorStatus` next to the compaction horizon | D4: makes the floor visible |
| `key rotate` / `key set` / `key rm` | log pass, THEN `Blobs.rekey`, reported separately | D3 |

## 8. Tests the integrating side should add

* Cross-key: two replicas, different key files, attachment round-trips over the
  wire in `reseal`. The blob module proves this in-process (`a cross-key transfer
  re-seals on arrival`), not over the protocol.
* Keyless hub: `passthrough` only; a `reseal` request is refused, not guessed.
* D2: a partition-token connection asking for a digest referenced only by
  another partition gets the SAME bytes as for an absent digest.
* D2 roles: a `viewer` `blob-put` is refused; an `editor` one is accepted.
* D4: one device one op behind → `FloorBehindLog`, the diagnostic names it, and
  `stat` shows it as the blocker.
* D3: rotate, kill between passes, rerun: blobs finish, log untouched.
