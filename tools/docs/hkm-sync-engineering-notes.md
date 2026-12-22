# hkm sync — review findings and backlog

A line-by-line review of the sync engine (`tools/src/sync/`, `tools/src/commands/sync.zig`),
with what was **measured** separated from what was reasoned. The same material, with the
architecture around it, is `hkm-sync-architecture.pdf` §15.

**Fixed** items are in the tree and covered by the engine's own suite (161 tests,
`zig test src/sync/root.zig`, and part of `zig build test`).
**Open** items are proposals, deliberately not implemented.

Findings 12–19 came out of a second pass asking one question — *is this ready for
production* — and the answer was no. Findings 26–30 came out of asking it a second time,
after the feature work, and the answer was still no. Each finding was **reproduced against
a running `--release=safe` server** before it was fixed, and each has a regression test
now.

The single most useful thing in this document is that the suite was green throughout every
period in which these were exploitable. Twice that was worse than it sounds: finding 26 is
a whole module whose tests were never executed, and findings 27–29 were in code that
compiled without a warning.

---

## How the measurements were taken

`--release=safe` build, server on loopback, RSS sampled with `ps -o rss=`. "Large
connection" = one connection that sends a single 4 MiB protocol line (under the 8 MiB
ceiling) and disconnects. Debug builds were **not** used for memory numbers: the kernel's
`memory.Manager` turns on `never_unmap` and `retain_metadata` there, which keeps freed
pages mapped on purpose and would have inflated every figure.

| Workload | Before | After |
|---|---|---|
| idle baseline | 2.4 MB | 2.7 MB |
| + 10 large connections | 95 MB | 2.9 MB |
| + 30 large connections | 197 MB | 2.9 MB |
| + 60 large connections | 328 MB | 3.0 MB |
| + 500 small connections | still climbing | 3.0 MB |
| after 10 s idle | 282 MB, never returns | 3.0 MB |

The second pass added a per-document index, so a read is no longer a scan of the whole
realm. Same realm for both columns — 30,000 ops across 5,000 documents, 2.9 MB of log —
built with the old binary and copied, so the two are byte-identical:

| Operation | Before | After | |
|---|---|---|---|
| `ls c` (6,000 ops / 1,000 docs) | 0.09 s | 0.01 s | 9× |
| `ls c` (30,000 ops / 5,000 docs) | 1.98 s | 0.06 s | **36×** |
| `compact` (6,000 ops / 1,000 docs) | 0.33 s | 0.08 s | 4× |
| `compact` (30,000 ops / 5,000 docs) | 3.26 s | 0.19 s | **17×** |
| idle RSS (30,000 ops) | 9.7 MB | 11.6 MB | +1.9 MB |

The ratios growing with realm size is the point: both paths were quadratic in the number of
documents and are now linear. The index costs about 64 bytes per op — 20% more resident
memory on that realm — and the log stays the source of truth, so it is rebuilt at open and
after every compaction rather than persisted.

Memory stays flat with it: on the 30,000-op realm, 11.5 MB idle → 11.9 MB after 60
connections each carrying one 4 MiB message, and 11.9 MB five seconds later.

---

## Fixed — memory

**1. The server ran on the per-command arena.** `hkm sync serve` was handed `CmdScope`'s
`ArenaAllocator`, whose `free` is a no-op for anything but the most recent allocation, so
every free in the server, store and log was discarded. RSS tracked the *total work done*
rather than the work in flight: an unbounded leak by construction, and a scheduled OOM for
any long-lived process.
→ `lib/memory.zig:200` (`LongLived`: `DebugAllocator` in debug so a real leak still fails
loudly, `smp_allocator` in release), used at `commands/sync.zig:301`.
**If you embed the engine, pass a real allocator** to `Store.open` and `Server.init`: an
arena will work, pass every test, and grow until the process dies.

**2. Per-connection buffers kept their high-water mark** for the life of the connection —
one 8 MiB push on a device that then idles for a day cost 8 MiB for the day.
→ `sync/server.zig:231` (`big_buffer_bytes`), `:302` (`trimBuffers`), and the arena is
reset `.free_all` rather than `.retain_capacity` above that ceiling.

**3. A fragmented WebSocket message had no ceiling at all.** A single frame was capped by
`ws.parseHeader`; a run of continuation frames was not, so one client could make the
server buffer without limit.
→ `sync/server.zig:411` — refused at the same 8 MiB line ceiling the TCP path uses, close
code 1009.

**4. `Client.last_error` leaked one message per refusal.** It was allocated with the
client's allocator, overwritten by the next refusal and never freed. Six tests worked
around it by calling `free` by hand, which was the tell: the field had no owner. Harmless
in a CLI that exits; a steady bleed in a device runtime retrying a rejected token.
→ `sync/client.zig:141` `clearError`, `:151` `setError`, freed by `close`; the six manual
frees are gone from the tests.

**5. `SyncReport.push_error` / `pull_error` had no owner either.**
→ `sync/client.zig:359` `SyncReport.deinit`, called by the CLI.

**6. Latent use-after-free on the connection's device name.** `Conn.name` was a slice into
the per-message arena, which is reset the moment that message is answered. Not reachable
today — a guard in `Store.ack` ("only set a name that is still empty") happens to stop the
read — but one reasonable change to that guard turns it into recycled bytes written to
`devices.json`, and an unparseable `devices.json` is a lost set of ack cursors.
→ `sync/server.zig:261` — an inline 128-byte copy, the validated maximum.

## Fixed — durability, correctness, cost

**7. Metadata writes were atomic but not durable.** `realm.json`, `devices.json` and
`peers.json` went through a temp file and a rename with no `fsync` between, so a crash can
leave the rename durable while the bytes are not. The realm then comes back with an empty
`devices.json`, the ack cursors are gone, and compaction prunes ops a device still needed.
→ `sync/store.zig:567` — create, write, `sync`, then rename.

**8. A pushed batch fsynced once per op.** `applyRemote` called `Log.append` per op, which
fsyncs under `.always`: 501 flushes for a 500-op push, while a comment in the same function
claimed one. Crash semantics are identical either way — an interrupted batch leaves a
prefix of complete records plus a torn tail, which recovery already handles.
→ `sync/store.zig:300`. Not measurable on APFS (200 ops: ~10 ms either way); it is the
difference on ext4/XFS and on network storage.

**9. Every pull scanned the log from record zero** to find the cursor. Entries are appended
in sequence order, so the scan was never necessary.
→ `sync/log.zig:360` `firstAfter` — binary search.

**10. `change_generation` was written in three places and read in none.** The server's own
module header describes a long poll that waits on it; the implementation re-scanned the
whole log every poll interval, per waiting device — the one cost a long poll exists to
avoid.
→ `sync/server.zig:591` — the poll compares the counter and skips the scan.

**11. A test gap, found the hard way.** No test sent a message larger than the
per-connection buffer ceiling. The first version of fix 2 called `shrinkAndFree` with a
capacity where it wanted a length; it passed all 293 tests and then killed the server on
the first large push, during the measurement run. This is the codebase's documented failure
mode: a coherent but false belief about something the code calls, invisible to the compiler
and to a suite that never exercises the branch.
→ test *"a connection survives a message larger than its buffer ceiling"*. The same lesson
landed again in the second pass from the other direction: the four new regression tests
immediately failed on a **leak in the open path that had always been there**, which no
existing test reached.

---

## Fixed — the production-readiness pass

**12. One JSON line killed the server, before authentication.** `parseOp` did
`.counter = @intCast(intOr(obj, "ctr", 0))` on a value straight off the wire. `@intCast` of
an integer that does not fit is a panic, `dispatch` parses the line *before* it checks the
auth state, and the whole process exits — taking every other device's sync with it.
Reproduced with `{"t":"push","ops":[{…,"ctr":-1,…}]}` on an unauthenticated socket:
`thread panic: integer does not fit in destination type` at `proto.zig:189`. `"proto":-1` on
a `hello` did the same thing.
→ `proto.zig` `u32Or`, range-checked; every u32 read off the wire goes through it. Test
*"a counter outside u32 is a bad field, not a crash"*.

**13. A second crash past the token.** `Clock.observe` did `remote.counter + 1` on an
attacker-supplied u32. `"ctr":4294967295` with a wall inside the drift ceiling →
`panic: integer overflow` in `applyRemote`. Nothing bounded the counter: not `validate`,
not the decoder.
→ `hlc.max_counter` (1 << 24) rejected in `observe` *and* in `Op.validate`, so no path can
put an unusable timestamp in a permanent log; the additions are saturating as a second
belt. Tests in `hlc.zig` and *"a crafted logical counter is rejected and the server lives"*.

**14. 512 silent sockets locked the realm, pre-auth.** Connections are counted at `accept`,
and `fill()` blocked for ever, so opening `max_connections` sockets and sending **nothing**
refused every real device indefinitely. Reproduced: 512 connections, zero bytes sent, and a
correctly-tokened device got `refusing connection: at the 512-connection ceiling`.
→ `Options.idle_ms` (120 s default) and a tighter `handshake_ms` (10 s) before `hello`,
implemented with `io.operateTimeout` on a `net_read`. `--idle <seconds>` on `serve`.

**15. Two writers destroyed each other's acknowledged writes.** Nothing locked a realm.
Two `serve` processes on one directory both bound, both answered
`{"accepted":1,…,"cursor":4}` — and only one op was on disk. The likelier version is worse,
because the CLI is documented: with a server live, `hkm sync set` printed `✓ set … → seq 4`
and exited 0, and that write was gone. A device told its push committed drops it from its
outbox, so the loss is final and silent.
→ an exclusive advisory lock on `<dir>/lock` held for the life of a writable store
(`error.RealmBusy`); read-only opens take none, so `stat`/`log`/`verify`/`get`/`ls` still
work against a live realm. A filesystem without advisory locks is reported at startup
rather than silently unprotected. Test *"a realm refuses a second writer and still serves
readers"*.

**16. One flipped byte destroyed the history behind it.** `Log.parse` could not tell
mid-file corruption from a torn tail: it stopped at the first bad record and, on any
appendable open, truncated the file to that point. Measured on a 60-op realm with one byte
flipped inside record 5: a single ordinary `hkm sync set` took the log from 5,534 to 485
bytes — **60 documents to 5** — with no warning and exit status 0. `hkm sync verify` named
it correctly; `hkm sync stat` called it *"a torn tail — this replica died mid-append"*,
which is the one description that tells an operator to ignore it.
→ `parse` now records `corrupt_at_offset` separately from `dropped_bytes`, an appendable
open refuses with `error.LogCorrupt`, and truncation moved to an explicit
`hkm sync verify --repair` that first prints how many records and bytes are at stake.
`stat` reports corruption as corruption. Test *"a corrupt record refuses an appendable open
and loses nothing"*.

**17. Partitions were not a boundary of any kind.** `crdt.fold` and `collectDoc` keyed a
document on `(collection, doc)` only, and the `doc` protocol message had no partition field
at all. So two tenants' same-named documents folded **into each other** — the later write
won for both — and a device scoped to one tenant could read the other's by name.
Reproduced: a pull with `partition=tenantA` correctly returned only tenantA's op, and then
`{"t":"doc","collection":"patients","doc":"p1"}` on the same connection returned
tenantB's secret.
→ a document is `(partition, collection, doc)` everywhere: `fold`, `collectDoc`,
`documentJson`, `documentIds`, `collections`, the compaction self-check and the prune
marker. `DocReq` carries a partition, and `hkm sync get`/`ls` take `--partition`.
Test *"two partitions holding the same document id do not fold into each other"*.

**18. …and scoping the fold is still not access control.** The client chooses the partition
it names, so correctness alone leaves any token holder able to ask for any partition.
→ `--partition-token <partition>:<secret>`. A connection that authenticates with one may
read, pull and push **only** inside that partition; anything else is `out_of_scope`, and a
push is refused whole if any op in it falls outside. The realm-wide `--token` still grants
everything, which is what `clone` and server-to-server sync need. Test *"a partition token
grants exactly one partition"*.

**19. Any web page could take over a loopback realm.** No `Origin` validation existed, and
a loopback bind needs no token by design. WebSocket is not subject to the same-origin
policy, so a handshake carrying `Origin: https://evil.example.com` was answered
`101 Switching Protocols`, became a replica, and read the data.
→ `Options.allowed_origins`. A request carrying **any** `Origin` is refused `403` unless the
origin was named with `--origin`; a native client sends none and is unaffected.

### Also fixed in the same pass

- **Compaction read freed memory.** It took `self.log.options` *after* `self.log.close()`,
  and `close` ends with `self.* = undefined` — a real 0xAA fill in a safe build. Measured:
  `max_bytes` came back as `12297829382473034410`, so the 512 MiB ceiling silently stopped
  existing; `sync` survived only because `.always` happens to be enum value 0. Options are
  captured before the close now. Test *"compaction keeps the log's options"*.
- **Unknown CLI flags became data.** They fell through to the positional list, silently:
  `--tcp 127.0.0.1:9811` left the server on the default port, `set c d f --str value` wrote
  the literal `--str` into a permanent log, and a mistyped `--tokn` started a server with no
  authentication. An unrecognised `--flag` is now an error before any work happens.
- **A leak on every failed open.** `parseMeta` duped the realm name and `openWithMeta` could
  fail after it; the store's own `dir`, device table and index leaked the same way. Found by
  the new tests under `DebugAllocator`, and it predated this pass.
- **`appendBatch`'s fsync guard was wrong** on a partial failure: an interrupted batch left
  records in the page cache that no later call would flush, because the sender's retry
  deduplicates every op and reports success. It is dead code today (tests only), fixed
  rather than deleted because compaction now uses the same one-flush-at-the-end shape.
- **A rename was atomic but not durable.** `writeFileAtomic` flushed the file and not the
  **directory**, and the rename is a change to the directory. `syncDir` after every rename,
  including compaction's swap.
- **Read errors were reported as a clean disconnect.** `fill()` returned `false` for every
  failure, so real transport errors looked like "the client went away".

---

## Fixed — the feature pass: transports, rooms, durable streams

A third pass added the three things a deployment kept having to build above the engine: a
transport policy, a room/project hierarchy, and a durable reader. Each found defects of its
own, and each was reproduced against a running `--release=safe` server rather than argued
from the code.

**20. A heap-owned presence record had two owners, and both freed it.** The connection that
announced a device's name and rooms owned those slices, and so did the registry the server
kept them in; the ordinary teardown path freed both. Found by the first `who` test under
`DebugAllocator`.
→ `Presence` holds **fixed inline buffers** — 128 bytes of name, 1,024 bytes of
newline-joined rooms — so the registry owns no pointer into a connection. That is why
`join` caps at 32 rooms: the cap is what makes the record allocation-free, not a
performance tuning. A `presence_closed` flag, set under the mutex in `Server.deinit`, stops
a connection deregistering into a registry that is going away. The decision is in the
source as a correctness note, because the next reader will otherwise "optimise" it back.

**21. The HTTP bridge read one reply out of step.** Every request body replays `hello`,
because an HTTP request may arrive on a connection the server has never authenticated —
through a load balancer that is the normal case. The replayed `hello` produced an extra
`welcome`, so the client's `expect("pushed")` read the `welcome` instead and every exchange
was one line behind.
→ The client swallows exactly one leading line, and **only if it is a `welcome`**. A
refused hello still surfaces as the error it is, which a blind skip would have hidden.

**22. `who` with an empty scope was refused for a scope-token connection.**
`covers("acme", "")` is false, so asking "who is online?" without naming a scope was
answered `out_of_scope` for precisely the connections that cannot name the realm root.
→ An empty `who` scope now means *my own granted subtree*, which is the only thing it could
usefully mean.

**23. A double `Client.close()` was a segfault, not a no-op.** The transport-fallback path
has an `errdefer self.close()` and also closes explicitly before re-dialling, so a failed
upgrade freed the same buffers twice — `0xaaaaaaaaaaaaaaaa` inside `memset` in a safe
build.
→ `close()` guards on a `closed` flag and is idempotent.

**24. `watch` could not reconcile against a server started `--no-http`.** It failed with
`PeerRefused`, which is the wrong half to lose: the catch-up is the one a device cannot
skip, and without it the device is live and **wrong**.
→ Phase one falls back to the line protocol on `PeerRefused`/`UnexpectedReply`, and
`FollowReport.reconcile_transport` reports which transport actually carried it, so "live
over HTTP long polling" shows up in a log rather than staying invisible.

**25. `watch --follow --live-above N` span when the room was quiet.** Below the threshold
`syncAndFollow` returns the moment the reconcile finishes, and the CLI loop went straight
back round — so a room with nobody in it cost a full reconcile as fast as the network
allowed, more traffic than a busy room. Measured by watching four rounds land in under a
second.
→ A round that never went live waits out the poll interval before the next one, in
one-second slices so ctrl-c still stops it promptly. Measured after: four rounds in 13 s at
`--wait 4000`, and a clean stop.

**Measured — a consumer group's backlog survives full compaction.** Group committed at
offset 20, consumer stopped, 60 further ops written, `compact --prune --keep 0` run: it
reclaimed exactly one op, the single superseded write below the offset the group was
holding. The consumer restarted with no `--from` and received all 59 remaining records.
That is the whole claim the feature makes, and it is now a one-script check (production
rules 10.7).

---

## Fixed — the production-hardening pass: TLS, credentials, backups

A fourth pass answered one question — *is this ready for production?* — and the honest
answer was no, for three reasons: the client could only ever reach a cleartext port, a
lost device could not be revoked without rotating a secret shared with every other
device, and the test suite had never run anywhere but one maintainer's Mac. Fixing the
first produced four defects in a row, three of them in code that compiled cleanly and
one of them a panic.

**26. A whole module's tests silently did not run.** `sync/root.zig` lists every module
*and* references each one inside a `test` block, because Zig analyses a file only when
something touches it. Adding `tls.zig` to the list but not the block compiled, passed,
and reported no tests missing. Discovered by deliberately breaking an assertion in the
new file and watching the suite stay green.
→ `_ = tls;` and `_ = creds;` added to the aggregator. The moment the file was really
analysed it produced **two compile errors that had been invisible** — a constant renamed
upstream (`max_cleartext_len`) and a `@typeInfo` field that does not exist in this Zig
(`.fields` on an enum, which is `.field_names`). The file header now says this out loud,
because the trap costs nothing to fall into and gives no signal at all.

**27. The TLS write buffer was 261 bytes short, and the symptom was a panic.**
`TlsClient.flush` asks the *underlying* writer for `min_buffer_len` contiguous bytes to
assemble one ciphertext record into. Sized at a reasonable-looking 16 KiB, that is 261
bytes below the 16,645 it needs. The shortfall does not surface as an error: the writer
tries to rebase, drains an empty vector, and the process dies inside `netWrite` with
`programmer bug caused syscall error: MSGSIZE`. On the first byte ever sent.
→ Both stream buffers are now `min_buffer_len + 4096`, and the test asserts the floor on
the **write** side as explicitly as the read side, since only the read side has an assert
in the standard library to catch it.

**28. `readVec` returning zero does not mean end of stream.** Its contract says so
plainly — "the number of bytes read, including zero, does not indicate end of stream" —
and zero is the normal state immediately after a flush, because it reports only what was
already in the buffer. The sync client treats a zero-length read as a closed connection,
so every single request died with `ConnectionClosed` while waiting for its reply.
→ `peekGreedy(1)`, which blocks until at least one byte has been decrypted, returns
everything buffered, and is the only call in that path that reports a true end of stream.

**29. `TlsClient.flush` does not flush the socket.** It encrypts what is buffered and
`advance`s the ciphertext into the stream writer's buffer; there is no call inside it that
could reach a file descriptor. Flushing only the TLS writer leaves the entire record in
userspace: the peer waits for a request that was never sent, and the request waits for a
reply that will never come. `std.http.Client` pairs the two flushes, which is the tell.
→ `write` and `close` each flush the TLS writer *and then* the stream writer. The comment
explains why both are load-bearing, because the second one looks redundant and is not.

**Verified end to end, not argued.** nginx `stream` terminating TLS on 127.0.0.1:9443 with
a certificate signed by a throwaway CA, proxying cleartext to a real `hkm sync serve` on
9777 — the production shape exactly. Then, against that:

| Case | Result |
|---|---|
| `--tls-ca ca.pem`, dialled as `localhost` (the cert's SAN) | **succeeds** — full chain and hostname verification |
| `--tls-ca ca.pem`, dialled as `127.0.0.1` | **refused** — "the certificate is not valid for that hostname" |
| system trust store, our CA not in it | **refused** — "the certificate chain is not trusted by this machine" |
| `--tls-insecure` / `--tls-self-signed` | succeeds, as documented |
| `https://…:9777` — the *cleartext* port | refused — "that port did not answer with TLS" |

All three transports were then driven over TLS: `who` and `clone` and `push` on the line
protocol, `watch` reconciling over the HTTP bridge and going live over a WebSocket, both
inside the encrypted stream. A cleartext control run on 9777 behaved identically, which is
what says TLS was the only variable.

**30. The suite had never run on the platform the server runs on.** CI cross-compiled the
launcher for four targets and never executed `zig build test` anywhere. For an engine
whose risk surface is fsync, file locks, torn-tail recovery and socket deadlines — the
places Linux and macOS differ most — a suite that only ever ran on one aarch64 Mac said
very little about the Linux box it would be deployed to.
→ A `zig-test` job runs the suite natively on `ubuntu-22.04` **and** `macos-14`, each in
Debug and ReleaseSafe, because ReleaseSafe changes inlining, allocation layout and timing
and has already been the cheapest way to catch a dangling slice that Debug tolerated.

---

## Fixed — the encryption pass: at rest, expiry, attribution

A fifth pass closed the three things the previous one had listed as missing: the log was
plain bytes on disk, a credential had no end date, and an op's authorship was whatever
the pusher said it was. Two of the five findings below are defects in the new work; three
are defects the new work exposed in code that was already there, which is the more
interesting half.

**31. A nonce derived from a record's offset would have been reused.** The first design
for the sealed record format had no nonce on the wire: it would be derived from the
record's byte offset, which is unique in an append-only file and saves 24 bytes per
record. It is unsafe *in this file*, and the reason is three files away — the torn-tail
repair truncates the log, so the next append lands at an offset a discarded record
already occupied. Same key, same nonce, two different plaintexts is the one failure that
breaks a stream cipher outright, and it would have been reachable by nothing more exotic
than a power cut followed by a write.
→ A random 24-byte nonce travels with every record. XChaCha20-Poly1305 rather than
AES-GCM precisely because a 24-byte nonce makes random generation safe without
bookkeeping. The reasoning is in the header of `vault.zig`, where the next person to
want those 24 bytes back will read it.

**32. The log ceiling measured the wrong number, and the test could not tell.** The
ceiling exists so a log cannot grow past what the open path will read back. An encrypted
record costs 44 bytes more on disk than in memory, and the first version checked the
in-memory image — so an append could be *accepted* and leave a file larger than its own
limit, which the next open refuses with `LogTooLarge`. An accepted write that turns into
a realm that will not reopen is the worst shape this failure could take.
→ The check counts bytes on disk, and `stat`, `logPressure` and the compaction report
were moved onto the same number so the two cannot disagree. The first test for this
**passed with the bug in place**: it set the ceiling so low that the second append was
refused either way. It now sets a ceiling with room for the cleartext record and not its
sealing, and asserts the real invariant — that whatever was accepted reopens under the
same ceiling.

**33. Compaction would have silently decrypted the realm.** `compact` builds a fresh log
beside the original and renames it over the top. It passes that new log an explicit set
of options, and the key was not among them. Nothing about the result looks wrong: the
realm keeps working, keeps answering, every op is intact — and it is now readable by
anyone who can read the directory. There is no error, no warning and no changed
behaviour to notice.
→ The derived key is captured alongside the options (which were already captured for a
related reason: `close` ends with `self.* = undefined`, a real `0xAA` fill in a safe
build, so reading `options` afterwards returned a 12-exabyte ceiling). A test asserts the
file's magic after a compaction, and reverting the fix makes the suite abort rather than
quietly pass.

**34. `cmdCred` and `cmdBackup` had never been compiled.** Both were reported as
"typechecked" by a previous pass, on the strength of `zig test` over a root that imports
the module. That claim was false: Zig analyses a function only when something *reaches*
it, and no test called either command. Linking an actual executable for the first time
produced a type error in `cmdCred` on the second line of its realm check — an ignored
`Stat` return — which would have broken `zig build` for anyone who ran it.
→ Fixed, and the lesson is recorded here rather than in a commit message: "it
type-checks" is a claim about what was analysed, and in Zig that is a much smaller set
than the file. The commands were then driven end to end from a real binary, which is how
the next two were found.

**35. `key set` opened the realm with the key it was about to write.** One `Secret` was
threaded through to every verb, which is right for every verb but this one: `key set`
has *two* keys, the one that opens the file now (none — the realm is cleartext) and the
one it is moving to. Opening with the target meant `key set` failed with "a key was
given, but this realm is NOT encrypted" — correctly, and uselessly, since it had been
handed the key it was about to write rather than the one that opens the file.
→ `current` and `target` are now separate in `cmdKey`, and the three sub-commands map
onto the two ends explicitly: `set` is none → key, `rotate` is key → new key, `clear` is
key → none. Found by running the command, not by reading it; the type system had nothing
to say, because both ends are the same type.

### Also fixed in the same pass

- **An expiry was checked only at the handshake.** Which is no expiry at all for the
  transport that matters: a WebSocket says hello once and may then stay up for days, so
  a device whose access had been withdrawn could keep it by simply not reconnecting —
  and that is precisely the device that would not reconnect. The check moved into
  `refusalFor`, which runs per operation, and covers reads as well as writes: a
  credential that has run out grants nothing, not "everything except writing".
- **An authenticated connection could push ops attributed to any device.** Forged
  authorship was the obvious half. The other half is worse and was not obvious: an op's
  identity is `(device, dev_seq)`, so writing in another device's name burns sequence
  numbers that device's own writes are later de-duplicated against and dropped as
  "already seen" — while that device is told each write landed and drops it from its
  outbox. A silent, permanent, one-sided loss available to any authenticated caller.
  The fix had to leave transitive replication working, since `syncOnce` deliberately
  offers a peer everything it has including a third replica's ops, so the rule binds the
  thing that *has* a device identity (a credential) and exempts the things that do not
  (the realm token, partition tokens), with `--may-forward` for a relay that should not
  hold the realm token.
- **`--expires-in 7d`, listed a second later, said "6d left".** Truncating division. It
  reads as an off-by-one in a field whose entire job is "is this about to stop working",
  so it rounds to the nearest unit now.
- **A bad flag *value* was reported as an unknown *option*.** `--expires-in 30x` printed
  "unknown option: --expires-in", which is a lie about a perfectly well-known option.
  Parsing now distinguishes the two.
- **`key new` refuses to overwrite an existing key file**, and writes 0600 *before* the
  bytes rather than after, so the file never exists — even for an instant — with the mode
  the umask would have given it. Overwriting a key file with no error is how a realm gets
  lost in silence.
- **There is no `--passphrase <value>` flag, deliberately.** A passphrase on a command
  line is in the shell history and in `ps` output for every user on the machine. The ways
  in are a key file, a passphrase file, or the *name* of an environment variable —
  `HKM_SYNC_PASSPHRASE` is read back out of the environment at resolve time, so the value
  never becomes an argument. Two key sources named at once is an error rather than a
  precedence rule, because a realm written under the wrong one of two keys is a realm
  nobody can open, and nothing would say so until the next restart.

### Found by driving the finished build, not by reading it

Three more, from a readiness pass that linked a real binary and ran the verbs
against a live realm. None would have been caught by the suite, because all three
live in the gap between "the code is right" and "the thing in front of an operator
works".

**36. Two hints pointed at flags that do not exist.** "no such key file" offered
`hkm sync key new --out realm.key`; `key new` takes a positional path and rejects
`--out`. So the one command printed at the moment somebody is already stuck fails
in its own right. The backup report had the same shape in a worse place: it ends
with `hkm sync verify --dir <dest>`, which on an encrypted backup fails with
`KeyRequired` — the first thing an operator runs on a fresh backup, printed by the
command whose entire job is to stop "my backup will not open".
→ Both corrected; the backup hint now carries `--key-file <key>` when the copy is
encrypted. A hint is a promise that a command will work, and nothing type-checks it.

**37. A failed rewrite crashed on the way out.** `rekey` and `compact` both close
the live log, rename the replacement over it and reopen. `Log.close` ends with
`self.* = undefined` — a real 0xAA fill in a safe build — so if the rename or the
reopen failed, the error returned to a caller whose `defer store.close()` then
closed that garbage: a wild file handle and a free of a pointer that was never an
allocation. The data was already safe at that point, which is what makes it
galling — the realm on disk is a complete log either way, and the process dies
reporting the error.
→ A `log_live` flag marks the window and `close` respects it. The regression test
walks into the window deliberately; with the guard removed it aborts with SIGABRT,
so it is a test that can fail.

**38. Replication is not encryption, and nothing said so.** `hkm sync clone` of an
encrypted realm writes a **cleartext** replica unless that clone is given a key of
its own — correct behaviour, since a key is a property of one file and not of the
protocol, but an operator who encrypts the server and clones it to a dozen
handsets has encryption at rest on one machine out of thirteen and no reason to
suspect otherwise. Verified against a live server rather than inferred: the clone's
oplog begins `HKMSYNCL`.
→ Documented in 7.13 as a thing that bites, alongside the limit of
`--passphrase-env`: on Linux `/proc/<pid>/environ` is readable by the same user and
by root, so naming a variable keeps a passphrase out of the shell history and out
of other users' `ps`, and nothing more.

---

## Open — proposals, in rough priority order

**A. Fold counter deltas during compaction.** Measured: 200 `inc` ops survived
`compact --prune --keep 0` unchanged — correctly, since every delta contributes to the sum.
A hot counter is therefore the realistic path to the 512 MiB ceiling and no amount of
compaction helps. Addition is associative, so a run of one device's deltas with no
`set`/`del` ordered between them can collapse into one synthetic delta below the prune
horizon; the existing before/after self-check already proves such a rewrite preserves every
document.

**B. Index devices by id; segment the log buffer.** `deviceSlot` is a linear scan, so a
500-op push on a realm with thousands of devices is millions of comparisons. The log is also
one contiguous `ArrayList`, so a 512 MiB realm needs up to ~1 GiB transiently while it
doubles, and the open path reads the whole file into one allocation.

**C. Per-DEVICE credentials and signed ops.** Membership (`--require-membership`) now
decides *what* a device may write, but a token is still shared by everyone in its scope:
there is no revocation of one device, and a token holder can author ops claiming *any*
device id — attribution is self-asserted, so membership constrains an honest device and not
a dishonest one. Today's answer is mTLS at the edge, which is sound but external. Any
signing scheme must stay optional and producer-first, exactly like the kernel's queue
signing.

**D. A `stats` protocol message.** Monitoring means scraping the CLI on the same host; a
sidecar cannot ask the running process anything, and `GET /healthz` answers only that the
process is listening. An anonymous-safe read-only message returning ops, bytes, cursor,
horizon, oldest `last_seen`, worst consumer lag and scope count would make the health check
meaningful rather than a TCP connect.

**E. An OOM window in `Log.append`.** If the index insert fails *after* the record reached
the disk, the in-memory state rolls back while the bytes stay. It self-heals — the next
append overwrites them and reopening treats the remainder as a torn tail — but reserving
index and entry capacity before the write would close it.

**F. A directory index.** With `--require-membership` on, every gated message calls
`directory.roleOf`, which spins up an arena, enumerates every `_member` document in the
group, and **materialises each one whose scope covers the path** before picking the
strongest role. That is a fold per member per message, in the same place the device
table's linear scan already sits (B). A group with a few hundred members pays it on every
push and every pull. The same answer fits both: an index built at open and maintained on
apply.

*(The former proposal "ship the HTTP bridge" is done — it is in `serve` on the same port,
on by default, `--no-http` to drop it, and it passes through the same three gates as every
other transport rather than having an authorisation story of its own.)*

---

## What held up under review

The merge layer is order-independent and proves it with shuffled folds rather than
examples. The log's framing, CRC and hash chain do what the header claims, including
telling a torn tail apart from tampering — a distinction most local stores cannot make at
all. Compaction verifies its own output before adopting it, and the two independent prune
guards (horizon *and* retention) are what stop a single-replica realm from erasing its own
history. The ops-as-offsets decision in `log.zig` prevents a whole class of dangling-slice
bugs, and the file says so, including that it was the second attempt.
