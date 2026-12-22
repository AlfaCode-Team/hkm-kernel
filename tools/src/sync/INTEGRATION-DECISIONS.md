# Rulings on what the parallel work escalated

Each subsystem was built in isolation against a file-ownership contract, and
each left the decisions that cross a boundary to be settled here. This file is
the record; the per-subsystem `*-INTEGRATION.md` notes are the edits.

---

## blob.zig D1 — sealed blobs assume a shared key, and the engine does not give one

**Escalated as:** a passphrase is stretched against the oplog's own random salt,
so two replicas given the same passphrase derive different keys and cannot
exchange sealed blobs. Read from the code, not run.

**Verified here, by reading both sides:** `vault.Secret.resolve` takes the
file's salt as a parameter; `Log.createSealed` mints it with
`vault.randomSalt(io)`, per file. The finding is correct.

**But it is not a defect in the log.** A KDF salt *should* be unique per file,
and two replicas never read each other's oplog — they exchange ops over the
wire. Per-replica keys are a property of the design, not an accident of it.

**The defect is in the transfer design.** `readStored`'s doc comment is right
about why it is attractive — "a sealed blob's frames go out still sealed, so
the server that serves a transfer needs no key and cannot read what it sends" —
and that is a property worth keeping: a hub can carry a clinic's attachments
without being able to open them. It is just not always available, and nothing
currently checks whether it is.

**Ruling: support both paths, and make the precondition explicit.**

1. **Sealed passthrough**, when sender and receiver hold the same key:
   `readStored` → `Receive.write`, exactly as built. Gate it on the sender's
   `key_id` equalling the receiver's — `keyIdOf(key, realm_id)` already exists
   and the manifest already carries the label, so the check costs nothing.
   On a mismatch, **refuse**; do not write frames a receiver can never open.
2. **Re-seal**, whenever the key ids differ — which is every passphrase realm,
   and any realm whose replicas hold different key files: `readPlain` on the
   sender, and a plaintext receive path that seals locally on arrival.

**This is the work that remains.** `Receive.write` takes *stored* bytes: it
validates the on-disk header and cuts back to a frame boundary on resume. There
is no plaintext receive path, so case 2 cannot be built from the current API.
It needs `Receive.writePlain(offset, plaintext)` that seals as it writes, with
resume still landing on a frame boundary — the frame geometry is already
computed rather than read, so the offset arithmetic carries over unchanged.

The wire is no less protected in case 2: ops already cross it in cleartext
inside TLS, so a plaintext blob frame is not a new exposure — it only gives up
the zero-knowledge-relay property, which case 1 keeps where it is available.

---

## blob.zig D2 — a digest is a capability, so `blob-get` bypasses scope isolation

**Escalated as:** without a server-side check that the digest is referenced from
a scope the connection covers, `blob-get` and `blob-stat` ignore partition
isolation, and `blob-stat` becomes a presence oracle for known content.

**Ruling: accepted, and it blocks the verbs.** This is the same property the
engine already enforces for ops — "a device subscribed to one room never
*receives* another's ops", filtered server-side — and an attachment path that
forgets it would be the single worst regression in the realm's access model: a
digest is 32 bytes, guessable for known content, and a clinic's scan is exactly
the known content someone would test for.

Required before `blob-get`/`blob-stat` ship:

- The server resolves the digest to the set of scopes whose live ops reference
  it, and refuses unless the connection's scope covers one of them. Same
  `scope.covers` segment-boundary rule as everywhere else, so `acme` grants
  `acme.clinic` and never `acme-corp`.
- `blob-stat` returns the **same** refusal for "not referenced in your scope"
  and "not here at all". Two distinguishable answers are the oracle.
- `--require-membership` applies to attachments too, with the same role rules:
  a `viewer` may fetch, only `editor` and `owner` may put.

---

## blob.zig D3 — rekey order

**Ruling: log first, then blobs**, as recommended. A crash between the two
leaves attachments under the old key with the log readable, which is a state an
operator can diagnose and fix by re-running; the reverse leaves the log sealed
under a key the header no longer advertises. `rekey` already skips files
already under the target, so the re-run resumes rather than restarting.

The CLI must say this: `hkm sync key rotate` has to do both passes and report
the blob pass separately, because a realm whose log rotated and whose blobs did
not is a realm that looks fine until someone opens an attachment.

---

## blob.zig D4 — a strict collection floor

**Ruling: keep it.** Collection requires every device *and* every consumer group
at the log's last sequence, which is stricter than the log's own compaction
(device horizon only). The reason given is right: the module cannot see which
blobs a device has already fetched, so a device holding an op whose attachment
it has not yet pulled would lose that attachment for ever, and "the photograph
is gone" is not recoverable from the log the way a pruned op is.

The cost is that one device a single op behind blocks all attachment
collection. That must be *visible*, not silent: `hkm sync stat` should print the
blob floor and which device is holding it, next to the existing compaction
horizon, and `collect` returning `FloorBehindLog` should name that device.
`hkm sync forget <device>` is already the escape hatch.

---

## notify.zig — no decisions escalated

Its own integration note records what it needs; nothing crossed a boundary that
another subsystem owns.

---

# C ABI (capi.zig) — rulings

## D5. `hkmsync_realm_clone` was added to the ABI. Accepted, and it is required.

The agent added a verb that was not on the list, on the grounds that without it
no binding can adopt a server's realm id, so every sync from a fresh device is
`RealmMismatch`. Verified by reading `store.adoptRealm` (store.zig:446): a
realm adopts an id only while it has no history, and `create` mints a random
one. So a binding that can only `create` and `open` can never reach a peer.
The verb stays, and every other SDK (JS, Kotlin, C#, Swift) must expose it.

## D6. A token over non-loopback cleartext is refused by default. Upheld.

The CLI warns; the ABI refuses unless `allow_cleartext_token` is set. The
agent asked to have this reversed if I disagreed. I do not. A warning is a
contract with a human at a terminal, and a binding has no terminal — in a
library the warning goes to a log nobody reads while the credential is already
on the wire. Divergence between the CLI and the ABI is the right outcome here
because their callers differ, and it must be stated in each SDK's README
rather than quietly inherited.

## D7. Strict JSON for values. Upheld, and this one should propagate inward.

`value.fromJsonText` turns a non-JSON string into a stored string, so `Ada`
without quotes becomes the string "Ada". Through a CLI that is forgiving; a
human typed it and can see what happened. Through a binding it means a missing
quote in generated code stores data that looks right and is not, forever,
in an append-only log. The ABI refuses it.

**This is the one place I would change the engine rather than the binding**,
but not now: `fromJsonText`'s leniency is relied on by the CLI's own argument
handling, and tightening it is a breaking change to a shipped surface. Noted
here so it is a decision and not an oversight.

## D8. `LogTampered` is declared and never returned. Confirmed, left alone.

Verified: `log.zig:140` declares it in the error set; no `return
error.LogTampered` exists anywhere in `log.zig`. A writable open of a
*tampered encrypted* oplog returns `LogCorrupt`, so the distinction the error
set promises is not actually drawn by the log.

`capi.zig:957` synthesises it — `encrypted() and recovery.corrupt_at_offset
!= null` → `TAMPERED`. That inference is sound: in an encrypted log a record
that fails is a failed Poly1305 tag, and a tag does not fail by accident the
way a checksum can on a bad sector. So the binding reports more precisely
than the engine does.

Ruling: **the capi mapping is correct and stays, and `log.zig` should
eventually return `LogTampered` itself** so the CLI and every other binding get
the same precision for free. Not done here because it changes what `hkm sync
verify` prints for existing users. Tracked, not fixed.

## D9. `Store.create` left a half-made realm behind. FIXED in store.zig.

The agent reported it as an observation ("the CLI has the same gap"). It is a
defect, and it was mine to fix as integrator.

`create` wrote `realm.json` with a random realm id and only then called
`openWithMeta`, which can fail — on the lock, or on the log. The leftovers
made the directory look like a realm, so `create` refused it afterwards as
`RealmAlreadyExists` (the operation was not retryable) and a clone that got
that far never reached `adoptRealm`, so every later sync against the real peer
was `RealmMismatch` permanently.

Fixed with `errdefer Dir.cwd().deleteFile(io, meta_path) catch {}` immediately
after the write. It is safe to delete unconditionally because the
`fileExists` check above it already proved the realm did not exist, so the
errdefer removes only what this call just wrote.

Guarded by a new test, *"a create that cannot open the log leaves no half-made
realm behind"*, which forces the failure deterministically by holding the lock
file open exclusively first. **Verified as a real regression test**: it fails
with the errdefer removed and passes with it restored. Engine suite 188/188.

`capi.zig` already passed its own "a refused clone leaves no realm behind"
check by cleaning up in the binding; it now gets the same guarantee from the
engine, and so does the CLI, which was never cleaning up at all.

---

# Scale ceiling — measured, then fixed twice

## D10. The documented ceiling was not the real one.

`max_bytes` (512 MiB) is a FILE ceiling. The log is read whole at open and two
indexes are built over it, so the number that actually binds is resident
memory, and it is **~2x the file**. Measured on this machine, release build,
`smp_allocator`, best of six opens:

| ops | oplog | open | peak RSS |
|---|---|---|---|
| 10,000 | 0.95 MB | 4.3 ms | 7.0 MiB |
| 100,000 | 9.5 MB | 40 ms | 18.9 MiB |
| 500,000 | 47 MB | 205 ms | 93 MiB |

So the default implies ~1 GiB resident and a ~2.2 s open — not a phone number.
`docs/hkm-sync.md` now states the measured figures and the caveats (one
machine, one op shape, release only) instead of implying 512 MiB is usable.

**The first measurement was wrong by 20x and I published nothing from it.**
The benchmark used `DebugAllocator`, which `memory.zig` only selects for debug
builds; release uses `smp_allocator`. The same 500k open was 4,588 ms under one
and 223 ms under the other. Any performance claim here has to name the
allocator or it is meaningless.

## D11. `indexOp` allocated a lookup key per op. FIXED in store.zig.

`docKey` `allocPrint`ed a joined `partition\0collection\0doc` key for EVERY op
at open, purely to ask whether the document was known, then freed it on the
hit — 500k allocations of which 495k were immediately returned. A profile put
**85% of the whole open** inside the allocator beneath that one function.

Fixed with `getOrPutAdapted` and a `DocTripleAdapter` that hashes the three
slices without joining them, so only a genuinely new document allocates.

Honest result: **20x faster in debug builds (4,588 ms → 232 ms), and no
measurable change in release.** `smp_allocator` absorbs that churn; mmap-per-
allocation does not. Worth keeping — it is the difference between a usable and
an unusable test suite at scale — but it is not a release-build speedup and
must not be described as one.

The adapter's hash MUST equal `StringContext`'s hash of the joined key or
lookups miss silently and documents come back empty. That equivalence
(streaming Wyhash == one-shot over the concatenation) was checked by running
it, before the code depended on it, and is now pinned by the test "an adapted
lookup finds a key the joined form stored".

## D12. Both indexes were growing by doubling. FIXED in log.zig.

~39% of release open was the op-id map's `grow`, rehashing every key already
inserted, log n times over.

First attempt estimated the record count from the file size with a
conservative minimum record length. **Reverted**: it over-counted ~4x on an
ordinary log, bought 6% of open time and cost **77% more peak RSS** (93 → 168
MiB). On a device, resident memory is the binding constraint, so that is the
wrong trade and the comment in the code says so.

Shipped instead: `countRecords`, a walk of the length fields only — no CRC, no
chain, no decode — giving the exact count, then one `ensureTotalCapacity` on
each index. **205 ms from 235 ms, with RSS unchanged at 93 MiB.** It stops on
exactly the two conditions the real parse stops on, so a torn tail is not
over-counted.

## D13. A transient pull rejection lost the write. FIXED in client.zig.

Reported by the Kotlin SDK agent, verified by reading `client.zig`, and worse
than reported: the cursor advanced past a rejected op AND the client `ack`ed
it, and an acknowledged cursor is what frees the PEER's compaction to reclaim
the record. A device more than `max_drift_ms` behind therefore lost those
writes permanently while the sender believed they were replicated — in an
engine whose claim is that no write is discarded.

`ApplyOutcome` now classifies: `retryableRejection(e)` is true for
`ClockDriftTooLarge`, `LogFull`, `LogTooLarge` and `OutOfMemory` — refusals
that may not hold next time — and false for anything that is a property of the
op itself, which must NOT be held or the subscription wedges forever on a
permanently invalid op. `syncOnce` and the live follow loop both hold the
cursor just below the first retryable rejection, stop the page loop, and
report the count (`pull_retryable`, `FollowReport.retryable`).

Guarded end to end by the server test "an op refused by the clock guard is
held, not lost, and lands on the next sync", which pulls with a skewed clock,
asserts the cursor stopped at 1 rather than 2, then re-syncs with the clock
caught up and asserts the op arrives. **Verified as a real regression test**:
with the hold disabled the cursor reaches 2 and the test fails.

## D14. A float with a large exponent crashed every reader. FIXED in value.zig.

Reported by the JavaScript SDK agent as a 65-character float; verifying it
showed the bound is far lower than that. `{d}` renders a float in plain
decimal, so the length follows the EXPONENT: `1e300` needs 301 bytes and the
smallest denormal needs 326. The buffer was **64 bytes with `catch
unreachable` behind it**.

A float arrives in a pushed op and `Op.validate` does not bound its magnitude,
so any peer could write `1e300` once and panic every reader of that realm, on
every open that materialised the document. That is a remotely triggerable
availability bug, not a formatting nit — the most serious thing found today.

Fixed by sizing the buffer to the measured worst case (326, rounded to 384;
measured by formatting every f64 exponent with five mantissas each) AND by
replacing `unreachable` with a returned `ValueTooLongToRender`, because a
buffer sized by a comment is one edit away from being wrong and this one is
reachable from the network. `Store.CompactError` names the new error, since
compaction materialises state to verify its own output.

Guarded by "a float with a large exponent renders instead of crashing the
reader". Both halves are load-bearing: restoring the 64-byte buffer fails the
test.

## D15. Documentation that is still deliberately out of date.

`docs/hkm-sync.md` still says there is no client SDK, no peer-to-peer
transport, no ordered-list/text CRDT and no attachment channel. All four are
now written — the `hkm-sync-{js,kotlin,csharp}` repositories, `capi.zig`, `discovery.zig`, `seq.zig`,
`blob.zig` — and none is wired into `root.zig` or the CLI yet. The doc
describes what the shipped binary does, so it stays as it is until the
integration lands. Updating it first would be the one kind of documentation
error that cannot be caught by reading the code.

## D16. A whole float could not be read back above 2^63. FIXED in value.zig.

`{d}` prints 1e19 as `10000000000000000000` — no point, no exponent. The wire
carries `vt` separately, but `parseOp` reads the number with std.json FIRST,
and a bare integer literal beyond i64's range comes back as `.number_string`,
which the `float` arm has no case for: `BadField`. **The engine wrote ops it
could not read back.** Below 2^63 the value survived only because that arm
also accepts `.integer` and converts — working by luck, not by contract.

Fixed by appending `.0` when the rendered text has no `.` or exponent. Two
bytes, and every float now renders as a JSON float.

Consequence to accept deliberately: a rendered document shows `1.0` where it
used to show `1`. That is the more faithful answer — the value IS a float —
and the JavaScript SDK already wrote it that way, so this moves the engine
onto the SDK's behaviour rather than away from it. **The Kotlin and JS golden
files that pinned the old rendering must be regenerated.**

Guarded by the proto test "a whole float survives the wire, including above
2^63". Disabling the suffix fails it with exactly `BadField`.

## D17. A prefix collision rendered a DUPLICATE KEY. FIXED in crdt.zig.

The worst of the three for a client author. `renderLevel` groups the paths
sharing a segment by walking a contiguous run, and the comment claimed a
sorted input makes that run contiguous. It does not: `.` is 0x2E, so a
separator-free sibling whose bytes fall below it sorts BETWEEN the prefix and
its children. With `a`, `a-x` and `a.b` the run for `a` broke in two and the
renderer emitted:

    {"a":1,"a-x":2,"a":{"b":3}}

Zig's own JSON parser rejects that as `DuplicateField`. So `documentJson`
could produce a legitimate document that a strict client could not parse at
all — and every SDK uses a strict parser.

Fixed at the source rather than in the renderer: `sortedPaths` now orders
segment by segment (`lessThanPath`), which makes paths sharing a prefix
contiguous by construction and makes the renderer's comment true. A strict
prefix sorts first, which is also where `renderLevel` expects the shadowed
leaf. Set MEMBER keys keep the plain byte sort (`lessThanString`) — they are
binary payloads and must not be split on `.`.

Guarded by "a prefix collision renders one key, and the document parses",
which parses the output with duplicate detection ON and covers a neighbour
sorting on each side of the separator. Restoring the byte sort fails it with
`DuplicateField`.

Consequence: key ORDER in rendered documents changes (`a.b` now precedes
`a-x`). JSON object order carries no meaning, but byte-for-byte golden files
in the SDKs will need regenerating — the JS SDK deliberately reproduced the
old grouping, duplicate key included.

---

# State at the end of this pass

Every suite green on the changed engine:

| suite | tests |
|---|---|
| `src/sync/root.zig` (the engine) | **193** |
| `src/sync/capi.zig` (engine + C ABI) | **211** |
| `src/sync/blob.zig` (attachments) | 64 |
| `src/sync/seq.zig` (ordered list / text) | 39 |
| `src/sync/discovery.zig` (peer-to-peer) | 25 |
| `src/sync/notify.zig` (push) | 140 |

The engine was 187 before this pass. The six added tests are the six defects
above, each verified by disabling the fix and watching the test fail.

Still NOT integrated into `root.zig`, `src/tests.zig` or the CLI: `blob`,
`seq`, `discovery`, `notify`, `capi`, `query`, `cloud`, `edge`. Known
collisions to resolve when they are: `notify.KindSet`'s `_pad: u2` must shrink
for seq's two new kinds; a mixed fleet cannot sync a log containing `lins`
/`ldel` (`UnknownKind`); logs with lists never shrink.

**Nothing in this session is committed, and nothing may be committed unless
the user asks in that message.**

---

# Findings from the cloud, edge and query agents

## D18. "Expiry is only checked at hello" — WRONG. Revocation — RIGHT, and FIXED.

The cloud agent reported both as one defect. Checking split them:

**Expiry was already enforced per operation.** `refusalFor` calls
`credentialLapsed()` first, for reads as well as writes, and there is a test
that holds a connection open across an expiry. `docs/hkm-sync.md`'s claim that
expiry applies to "every operation and not only at the handshake" is true.

**Revocation was not.** `cred_expires_ms` was cached at hello and
`reloadIfChanged` ran only at hello, so a credential revoked *because it had
leaked* kept working for as long as the holder kept the socket open — and a
WebSocket need never close. The doc was honest about this ("picks up on the
next connection"), so nothing published was false; the behaviour was just
weaker than it should be, and this is the one an operator reaches for in an
emergency.

Fixed: `Conn` now holds the credential id (128 bytes, provably enough —
`creds.issue` and the loader both put ids through `ids.validateName`, so
truncation, which would compare unequal and *look* like a revocation, cannot
happen), and `credentialRevoked()` is checked beside the expiry on every
operation. `reloadIfChanged` stats a file, so it is throttled to
`cred_recheck_ms` (1 s) rather than run per op.

One trap worth recording: the first implementation tested `find(id) == null`,
which **never fired**, because `revoke` sets a flag and keeps the entry —
`liveCount` skips it but `find` still returns it. The test caught that
immediately. Absence is still treated as revoked, since deleting `creds.json`
is a legitimate way to revoke everything.

Guarded by "revoking a credential takes effect on a connection that is ALREADY
up", verified as a real regression test.

## D19. "An empty token grants realm authority" — NOT a hole.

Confirmed the code does what the agent says: with no token, no partition
tokens and no credentials, every connection gets realm authority. But
`listen()` refuses a non-loopback TCP bind without a token
(`error.RefusingOpenBind`, with a test), so the tokenless case is
loopback-only by construction. Deliberate, guarded, and documented. No change.

## D20. Prune stranded a partly-acknowledged device. PARTLY FIXED — read this.

The edge agent found that compaction renumbers survivors densely from 1 while
only CLAMPING device cursors, and demonstrated divergence between federated
servers. It is not federation-specific. Measured at store level:

    BEFORE prune: lastSeq=10, ops after cursor 5 = 5 (seqs: 6 7 8 9 10)
    AFTER prune:  10 -> 5 ops, lastSeq=5, phone.acked=5
    ops the phone would receive next = 0

A phone that had acknowledged 5 of 10 ops was owed five writes; after a prune
it was owed none, and its document stayed at the old value permanently. A
partly-acknowledged device is the *normal* state of a phone.

**Fixed in `store.compact`:** each device cursor is now re-based to the count
of surviving ops whose OLD sequence was at or below it (`kept` is filtered out
of `all` in log order, so it ascends and the scan stops early). The phone
above re-bases to 0 and is owed all five survivors again. A device that had
acknowledged everything still re-bases to the end, so this does not turn a
caught-up device into one that re-reads the log. Guarded by "a prune re-bases
a partly-acknowledged cursor instead of stranding it"; the old clamp fails it
with `expected 0, found 5`.

**What this does NOT fix, and nobody should think it does.** A client pulls
with `since` taken from ITS OWN `peers.json`, not from the server's device
record. So the server's bookkeeping is now right — which stops the compounding
error where a stale cursor let the next prune discard ops no device had seen —
but a client's own stored cursor is still in the old numbering, and it will
still ask for `since = 5` and still receive nothing. **The end-to-end strand
is still there.** The edge agent demonstrated exactly that between two
servers, and `Federation.compact` refusing to prune while a sibling exists
remains necessary.

Two candidate real fixes, neither attempted here:

1. **Do not renumber.** `log.append` overwrites `seq` with `next_seq`
   unconditionally (log.zig:722), so this needs a compaction-only append that
   preserves the original. Gaps are already representable — `indexRecord`
   sets `next_seq` from the highest seq it parses, and `firstAfter` binary
   searches an ascending list. This is the smaller change and it needs no
   protocol work, so it is the one to try first.
2. **A log epoch in `welcome`**, with the client resetting its pull cursor
   when the epoch moves. Correct, but it is a protocol change and every SDK
   has to implement it.

This was left as a finding rather than a fix because compaction rewrites the
only copy of a realm's history, and I did not have the verification budget to
change that path safely in this pass. It is the top outstanding correctness
issue in the engine.

## D21. Relayed authors pin the prune horizon at zero. CONFIRMED, not fixed.

`applyRemote` calls `deviceSlot(o.device)` for every accepted op, registering
each op's AUTHOR with `acked = 0`. A device that only ever talks to server A,
whose ops reach B by relay, therefore pins B's `pruneHorizon()` at 0 for ever:
a relay can never compact. The edge agent demonstrated it.

Not fixed. The right shape is probably to distinguish a device that has
CONNECTED from one that has only been seen as an author, and let only the
former vote on the horizon — but that is the same safety-critical path as D20
and belongs with it.

## D22. A documented merge rule does not match the code. Doc change only.

The query agent reports that `crdt.zig:31` and `docs/hkm-sync.md` both say a
concurrent `sadd`/`srem` resolves **add-wins on an exact tie**, while the code
resolves by the total merge order (the later op wins) — and an exact tie
cannot occur at all, because `(hlc, device, dev_seq)` is total.

Not yet changed, because `docs/hkm-sync.md`'s comparison table leans on
"add-wins" as a differentiator and rewording it needs the same care as the
counter claim did earlier in this session. The code is right; the prose is
wrong; the fix is prose. Recorded so it is not mistaken for a code bug.
