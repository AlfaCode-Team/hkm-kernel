# `hkm sync` — device synchronisation with a lossless history

A sync engine built into the `hkm` launcher. One static binary, one directory
per realm, no service to sign up for. It is written in Zig and lives in
`tools/src/sync/`; the kernel's PHP is not in the path, because a device
syncing in a clinic with no uplink has a binary, not a runtime.

- [What it is for](#what-it-is-for)
- [Model](#model)
- [The merge rules](#the-merge-rules)
- [On disk](#on-disk)
- [The protocol](#the-protocol)
- [Commands](#commands)
- [Limits, stated plainly](#limits-stated-plainly)

Production rules and precautions are a separate document:
[`hkm-sync-production-rules.md`](hkm-sync-production-rules.md). Read it before
running this for anyone but yourself.

---

## What it is for

Offline-first sync engines agree on the hard part — converge without a
server — and differ on what they throw away to get there. Firestore resolves a
field by last-write-wins; Ditto resolves a register the same way and merges maps
add-wins; Atlas Device Sync (end-of-life 30 September 2025) ordered property
updates so the last one won. In each, **the write that loses a conflict is
gone**: not shown, not stored, not recoverable. That is fine until two people
edit one record, or somebody asks what a field held before.

Commutative counters are *not* the distinction, and it is worth saying so
plainly because it is an easy claim to get wrong. Atlas Device Sync offered an
increment operation precisely so concurrent `+1`s would not collapse, and its
docs set out the 10→11-instead-of-12 trap in those terms. Ditto's `COUNTER`
composes increments from every peer. Firestore's `increment()` is a server-side
transform that accumulates. A counter that adds up is table stakes among
serious engines; `hkm sync` matches them rather than beating them.

What it does differently is keep the losing write:

| | Firestore | Atlas Device Sync | Ditto | `hkm sync` |
|---|---|---|---|---|
| Conflict unit | field, LWW | property, LWW | register LWW, map add-wins | field, by kind (below) |
| Concurrent `+1` and `+1` | accumulates | accumulates | accumulates | **2** |
| Losing write | discarded | discarded | not documented as retained | **kept in the log** |
| Local history | opaque cache | opaque realm file | the app must model one | **append-only, readable** |
| Tamper evidence | none on device | none on device | not documented | **CRC + hash chain** |
| Self-hosted | no | no — EOL | server, commercially licensed | **yes, one binary** |
| Protocol | proprietary | proprietary | proprietary | **one line of JSON** |
| Price of a realm | per operation | n/a | per device and per byte, via sales | a directory |

Ditto's own guidance is the clearest evidence for that row: to get an audit
trail out of it, its best-practice page has you *model* one — statuses keyed by
timestamp in an add-wins map, so nothing is overwritten. That is this engine's
default, in the log, for every field.

What the platforms have and this does not is also worth saying out loud, and
the list is long: client SDKs for every language, an embedded queryable
database, peer-to-peer transports that need no server at all, attachments, a
global edge network, push notifications and managed backups. This is an engine,
not a platform — see [Limits](#limits-stated-plainly).

---

## Model

**Realm** — one synchronising data set, in one directory. A tenant, a clinic, a
branch. A realm has a 64-bit id shared by every replica of it; a replica that
meets a server holding a different realm id refuses to merge, because merging
two unrelated histories into one log cannot be undone.

**Replica** — a directory holding a realm. A server replica and a phone replica
are the *same structure*: there is no "client mode". Each has a device id, each
writes offline into its own log, each converges with anyone it later talks to.

**Device id** — 64 random bits, minted offline, printed as 16 lowercase hex
digits. It is also the final tiebreak in the merge order, so it must be
comparable, and it must never be reused: a reused device id means two different
ops share an identity and one of them is silently deduplicated away.

**Op** — the only unit of change. `(device, dev_seq)` is its id: a replica id
and that replica's own counter. Minted offline, stable across retries, which is
what makes the protocol idempotent — at-least-once delivery of ops with stable
ids *is* exactly-once application.

**Collection / document / path** — `patients` / `p-001` / `vitals.bp.systolic`.
Paths are dotted, up to 8 segments.

**Scope** — the unit of subscription and of access control, and a dotted path at
most four segments deep: `group.project.room.sub-room`. It rides in the op's
`partition` field, and it is part of a document's identity, so the same document
id in two scopes is two documents. A pull can be filtered to one scope, or with
`deep` to a whole subtree, and the filter is applied server-side, so a device
subscribed to one room never *receives* another's ops. Prefix matching is on
segment boundaries: `acme` covers `acme.clinic` and does **not** cover
`acme-corp`.

**Directory** — the groups, projects, rooms and member rows, which are ordinary
CRDT documents in the same log (collections `_group`, `_project`, `_room`,
`_member`). They are created offline like anything else, they merge rather than
last-write-wins, and a grant stays in the history after the access is gone. With
`serve --require-membership`, a device must appear in a room's member list to
touch it, and its role — `owner`, `editor`, `viewer` — decides whether it may
write. Roles inherit downward and the strongest wins.

**Consumer group** — a named, durable read position stored inside the realm, for
a reader that is not a replica. Its committed offset is a floor under
compaction, so a pipeline that was down does not come back to a reclaimed
backlog.

**Cursor** — a log sequence number. Each replica assigns its own; a device
remembers how far it has pushed to and pulled from each peer, and tells the
peer how far it has acknowledged. Those acknowledgements are what make
compaction safe.

---

## The merge rules

Ops are folded in a **total order**: HLC, then device id, then that device's
sequence. The order comes only from the ops, so every replica folds the same
set into the same document — no dependence on arrival order, on who connected
first, or on a server being present at all.

| Kind | Meaning | Conflict behaviour |
|---|---|---|
| `set` | last-write-wins register at a field | the greater stamp wins; the loser stays in the log |
| `del` | field tombstone | ordered, so a later `set` legitimately resurrects the field |
| `inc` | add a delta to a counter | **commutative** — two offline `+1`s give `+2` |
| `sadd` | add a set member | union |
| `srem` | remove a set member | the greater stamp wins; an **exact** tie is broken by device id, not in favour of the add |
| `docdel` | document tombstone | clears fields below it; a later field write resurrects the document with only what was written after |

A field's *type* is decided by its newest op: `sadd` on a register makes the
field a set, `set` on a set replaces it with a register. The old shape is not
merged in — a set and a scalar have no meaningful union — but it stays in the
log.

**Hybrid logical clocks.** A wall-clock reading that never goes backwards, plus
a counter for ties. If op B was created on a device that had already seen op A,
then `B.hlc > A.hlc` whatever the device clocks say. A remote clock more than
five minutes ahead of local time (`default_max_drift_ms`) is **rejected**, not
adopted: HLC takes the maximum it has seen, so one op stamped with the year 3000
would otherwise win every conflict for ever.

**Counters and registers interact deliberately.** `set 10` then `inc 1` is 11 —
a register value is the counter's base. `inc 5` then `set 0` is 0 — a later
`set` resets it. Integers stay integers until a float delta arrives.

**Prefix collisions.** A document can hold both `a` and `a.b`; JSON cannot show
both under one key. The deeper path wins the *view* and the scalar is omitted
from it — never from the log, where `hkm sync log` still shows it.

---

## On disk

```
<realm>/
  realm.json     identity: format, name, realm id, THIS replica's device id
  oplog.hkml     the append-only log            — ENCRYPTED when a key is set
  devices.json   every device seen, its ack cursor, and whether it is forgotten
  peers.json     what we have exchanged with each peer (an optimisation only)
  consumers.json a committed offset per named reader
  creds.json     per-device credentials: SHA-256 hashes, never secrets
```

**Record framing.** `[u32 len][u32 crc32(payload)][u64 chain][payload]`, after a
32-byte file header (`HKMSYNCL` + format version).

- `crc32` catches the ordinary disaster: a record half-written when the power
  went, a bad sector, a truncated copy. Recovery stops at the first record that
  fails and drops the torn tail — a partial op is not an op.
- `chain` is `Wyhash(previous_chain, payload)`. The CRC proves a record is
  intact; the chain proves the *sequence* is. Rewriting one op in place — the
  easiest way to tamper with an otherwise append-only file — keeps every CRC
  valid and breaks every chain value after it. That is what `hkm sync verify`
  reports, and it is a question Firebase and Atlas cannot answer about a device
  at all, because their local store is a mutable database file.

**Durability.** `fsync` after every append by default; a batch fsyncs once at
the end. `devices.json` and `peers.json` are written to a temp file and renamed,
because a half-written cursor file makes compaction prune ops a device still
needed.

**Encryption at rest is a second file format, not a second data structure.** With
a key set (`hkm sync key set`), the header magic becomes `HKMSYNCE` and each
record is written as `[u32 sealed_len][nonce 24][ciphertext][tag 16]`, where the
ciphertext covers the record header *and* the payload — so the CRC and the chain
are inside the sealed bytes too, because a 32-bit checksum of a known plaintext
is a way to confirm a guess about what a record says. Only the length stays in
the clear, because nothing can find the next record without it.

In memory the image is identical either way: the cleartext header and cleartext
records. So the index, the binary search by cursor, the fold, `verify` and
compaction are the same code on an encrypted realm as on a plain one, and only
two seams know about the key — the write path seals on the way to the file, and
the open path unseals on the way back. The file is read and rewritten in place
as it is decrypted, because the image is always shorter, so opening an
encrypted realm costs no more memory than opening a cleartext one.

The cipher is XChaCha20-Poly1305. Its 24-byte nonce is the property that
matters here: a nonce can be drawn at random per record with no bookkeeping,
and that is required rather than merely convenient — the torn-tail repair
truncates the file, so the next append lands at an offset a discarded record
already used, and a nonce derived from the offset would then be reused under
the same key. Each record's associated data is its offset, its length and the
file's salt, so a record cannot be slid along the file or lifted into another
realm's log that shares a key. Tampering fails authentication rather than
merely failing a checksum, and because the key is checked against a value in
the header first, a tag failure is reported as an edit and not as a wrong key.

**Op counters are derived, not stored.** A device's next `dev_seq` is one past
the highest it already has in the log. A counter in a side file can be rolled
back by a restore and then reuses an id; the log cannot drift from itself.

---

## The protocol

One JSON object per line, over TCP or a unix socket — and the *same* line
inside a WebSocket text frame, so a browser or a React Native runtime speaks it
without a gateway, and the *same* lines in an HTTP body for a client that cannot
hold a socket. **Three protocols, one port, and the first byte decides:** a
protocol line starts with `{`; an HTTP request naming `Upgrade: websocket` with
a key gets a `101`; any other HTTP request goes to the bridge (`POST /sync`,
`GET /healthz`). `serve --no-http` turns the third off.

Client → server:

```jsonc
{"t":"hello","device":"18eab3d291309a74","name":"pixel","token":"…","realm":"…","proto":1}
{"t":"push","ops":[ … ]}
{"t":"pull","since":42,"limit":500,"partition":"","collection":"","wait_ms":25000,"exclude_self":true,"deep":false}
{"t":"ack","cursor":42}
{"t":"doc","collection":"patients","doc":"p-001"}
{"t":"ping"}
{"t":"join","rooms":["acme.clinic.triage"]}
{"t":"who","scope":"acme","deep":true}
{"t":"consume","group":"billing","from":0,"resume_committed":true,"limit":500,"wait_ms":25000,"deep":true}
{"t":"commit","group":"billing","offset":913}
```

Server → client: `welcome`, `pushed`, `batch`, `acked`, `docval`, `pong`,
`joined`, `who`, `records`, `committed`, `error` (with a stable `code` and a
human `message`). `welcome` also reports what the server can do, so a client
need not probe:

```json
{"t":"welcome","proto":1,"realm":"90016cd5a4742965","server_device":"c03b65e354489eae",
 "cursor":0,"your_cursor":0,"online":1,"realm_name":"w",
 "transports":["line","ws","http"],
 "features":["rooms","presence","consumer-groups","deep-subscriptions"]}
```

`http` is absent from `transports` under `--no-http`, and `membership` appears
in `features` only when the server runs `--require-membership`.

**`join` and `who` are presence,** and presence is the one thing never written
to the log: it is true only while a socket is open, and a permanent history of
every connect and disconnect would be mostly noise that compaction could not
drop. A connection may declare at most 32 rooms, which is what keeps the
registry allocation-free.

**`consume` and `commit` need the realm token** (`not_permitted` otherwise),
because creating a group is the power to stop a realm's log ever shrinking. A
pipeline should also say `hello` with the all-zero device id: it is a reader of
the realm, not a replica of it. Records are committed *after* they are written
out, so a crash replays rather than skips, and op ids make the replay harmless.

An op on the wire:

```json
{"device":"18eab3d291309a74","seq":7,"wall":1764950400000,"ctr":0,"kind":"set",
 "partition":"","collection":"patients","doc":"p-001","path":"vitals.bp.systolic",
 "vt":"int","value":128,"log":91}
```

`vt` is the type tag — `null`, `bool`, `int`, `float`, `str`, `bytes` (base64),
`json`. It is not decoration: JSON cannot tell an integer from a round float,
and an engine that guesses turns `1.0` into `1` on the first round trip and then
disagrees with the device that wrote it. `log` is the sender's own sequence
number, carried so a puller can advance its cursor; the receiving store
*ignores* it when storing, because sequence numbers are local.

**Live updates are a long poll.** `pull` with `wait_ms` is held open until a
write lands (checked every `poll_interval_ms`, 50 ms by default) or the wait
expires. One direction at a time per connection: no second writer task, no
fan-out registry to keep in step with connection lifetimes, and nothing a proxy
between a phone and a server will not pass. The cost is honest — up to one poll
interval of delay.

**The anonymous probe.** `hello` with the all-zero device id means "I am only
asking". It may read; `push` and `ack` are refused, and it is *not* registered,
because a registered device's ack cursor vetoes compaction. `hkm sync clone`
uses it, and so should a read-only dashboard.

---

## Commands

```
hkm sync init [--name N]              create a realm
hkm sync clone <endpoint> [--token T] create a realm that replicates a server's
hkm sync serve [--listen a] [--socket p] [--token T]

hkm sync set <c> <d> <path> <value>   LWW field; value is JSON or a bare word
hkm sync inc <c> <d> <path> <n>       counter delta
hkm sync add|rm <c> <d> <path> <m>    set member
hkm sync del <c> <d> [path]           field, or the document with no path

hkm sync cred issue <id>              one revocable secret for one device
hkm sync cred revoke <id>             lock it out, server still running
hkm sync backup <dest>                a verified copy, taken hot

hkm sync get <c> <d>                  the merged document, as JSON
hkm sync ls [collection]              collections, or a collection's documents
hkm sync log [--since N] [--limit N] [--json]
hkm sync stat                         ops, size, cursor, devices, horizon
hkm sync devices                      every device and its ack cursor
hkm sync forget <device>              drop a dead device's hold on compaction

hkm sync now|push|pull <endpoint>     two-way, or one direction only
hkm sync watch <endpoint>             reconcile over HTTP, then live over a WebSocket
hkm sync who <endpoint>               who is connected, and on what transport

hkm sync group|project|room create <scope>   declare part of the hierarchy
hkm sync group|project|room ls [scope]       what the directory declares
hkm sync rooms                        scopes that actually hold data
hkm sync members <scope>              every device that may enter, and how
hkm sync grant|revoke <scope> <device>       --role owner|editor|viewer

hkm sync consume <endpoint> --group G read the log at a named group's own pace
hkm sync consumers                    every group, its offset and its lag
hkm sync retire <group>               release a dead group's hold on compaction

hkm sync verify                       re-check every CRC and the hash chain
hkm sync compact [--prune] [--keep DAYS]
```

Realm directory: `--dir`, else `$HKM_SYNC_DIR`, else `var/sync/default`.
Token: `--token`, else `$HKM_SYNC_TOKEN`. Endpoints are `host:port`,
`unix:/path`, or a bare `/path`.

A worked session:

```console
$ hkm sync init --dir hub --name clinic
$ hkm sync serve --dir hub --listen 127.0.0.1:9777 --token s3cret &

$ hkm sync clone 127.0.0.1:9777 --dir phone --name pixel --token s3cret
$ hkm sync set beds b1 ward '"A"'   --dir phone
$ hkm sync inc beds b1 count 2      --dir phone     # offline
$ hkm sync inc beds b1 count 5      --dir tablet    # offline, elsewhere

$ hkm sync now 127.0.0.1:9777 --dir phone  --token s3cret --name pixel
$ hkm sync now 127.0.0.1:9777 --dir tablet --token s3cret --name ipad
$ hkm sync get beds b1 --dir hub
{"count":7,"ward":"A"}
```

Seven, not two: both increments survived. That is the whole point.

`serve` **refuses** a non-loopback TCP bind unless a credential exists, every
token is at least 16 bytes, and `--insecure-cleartext` acknowledges that the
port carries cleartext. An open sync port is write access to the entire realm,
and the server speaks no TLS of its own, so the shape it is steering you
towards is a terminator in front and a loopback bind behind:

```
$ hkm sync serve --dir hub --listen 127.0.0.1:9777 --token "$SECRET"
$ # nginx stream { listen 443 ssl; proxy_pass 127.0.0.1:9777; }
$ hkm sync now https://realm.example.com --dir phone --token "$SECRET"
```

---

## Limits, stated plainly

- **There is no client SDK — there is a protocol.** Every platform competitor
  ships an embedded database with reactive queries bound into Swift, Kotlin,
  JS, Flutter and C#; an app subscribes to a query and re-renders. Here an app
  speaks JSON lines over a WebSocket, or runs the binary. That is deliberate
  — one implementation, no per-platform merge code to keep in step — and it is
  also the single largest piece of work between this and an app developer.
- **No peer-to-peer transport.** Two devices converge by both reaching an
  endpoint; one of them can be the endpoint (`serve` on a LAN address), but
  there is no discovery, no Bluetooth LE and no Wi-Fi Direct, so two phones in
  a room with no network do not find each other. Ditto's mesh is exactly this
  and is the reason to choose it over this engine.
- **No ordered list, and no text CRDT.** The kinds are register, counter, set
  and tombstone. A sequence with stable positions — a reordered task list, two
  people typing in one paragraph — has no representation here beyond a `json`
  blob that merges whole. Collaborative text is Yjs, Automerge or Loro, and
  this engine is not in that race.
- **Attachments go in the log or nowhere.** A value is capped at 1 MiB and
  lands in the oplog, which is memory-resident and compaction-bound, so a realm
  is not where scans and photographs belong. There is no separate blob channel
  with its own transfer path, which is how Ditto and Couchbase carry them. Put
  a URL in the field and the bytes in object storage.
- **The log is read into memory at open** and indexed there, so the real
  ceiling is resident memory, and it is **about 2x the file on disk** — not
  1x. Measured on an Apple M-series Mac, release build, ops of a one-field
  write, best of six opens:

  | ops | oplog on disk | open | peak RSS | RSS / file |
  |---|---|---|---|---|
  | 10,000 | 0.95 MB | 4.3 ms | 7.0 MiB | (baseline dominates) |
  | 100,000 | 9.5 MB | 40 ms | 18.9 MiB | 2.0x |
  | 500,000 | 47 MB | **205 ms** | **93 MiB** | **2.0x** |

  Records average ~95 bytes and open costs ~0.4 µs per op. The 2x is the bytes
  themselves plus the two indexes built over them: the op-id index
  (`(device, dev_seq)` → seq, for de-duplication) and the per-document index.
  A few MiB of it is the process itself, which is why the smallest row looks
  far worse than 2x and says nothing about the slope.

  So `max_bytes` — 512 MiB by default, `--max-log-mb` to change it — is a
  *file* ceiling that implies **roughly 1 GiB resident** and a ~2.2 s open.
  That is not a device-sized number. Size a realm by what the smallest replica
  can hold: a phone with 200 MB to spare wants its oplog under ~95 MB, which
  is around a million ops of this shape. Past `max_bytes` an append is
  **refused** with `LogFull` — the ceiling is a cliff, not a slope, and `stat`
  and `serve` warn from 75%. Compaction is what keeps a realm under it. This
  is built for device-sized working sets — a branch, a tenant, a phone — not a
  warehouse.

  Two caveats on those numbers, because a benchmark that flatters itself is
  worse than none. They are **one machine, one op shape, one SSD**: a realm of
  long strings, `json` values or many distinct documents will differ, and the
  per-document index grows with the document count, not the op count. And they
  are the **release** figure. A debug build is ~20x slower on open, so a test
  suite or a `-Doptimize=Debug` binary is not measuring the same thing.
- **One process per realm, and the engine enforces it.** A writable realm holds
  an exclusive advisory lock on `<dir>/lock`; a second `serve`, or a `set` while
  one is running, is refused with `RealmBusy` rather than silently overwriting
  the first writer's ops. Read-only verbs take no lock and work against a live
  realm. A filesystem with no advisory locks cannot enforce it, and `serve` says
  so at startup.
- **Per-device credentials, with expiry, rotation and revocation.**
  `hkm sync cred issue` mints one secret for one device, with its own scope, an
  optional `--read-only`, optional pinning to a device id, an optional
  `--expires-in 30d`, and `cred revoke` — which a running server picks up on
  the next connection. Only a SHA-256 is stored, in a server-local
  `creds.json` that is never put in the oplog. An expiry is enforced on
  **every** operation and not only at the handshake, so a long-lived WebSocket
  cannot outlive its own credential by staying connected. `cred rotate` mints a
  new secret for the same credential after a leak, keeping the id so an audit
  trail still reads true; `cred renew` moves the date without touching the
  secret. A credential may write only its own device's ops unless issued
  `--may-forward`, so it cannot forge another device's authorship — nor burn
  another device's `(device, dev_seq)` ids and have that device's real writes
  silently dropped as duplicates. The realm-wide token bypasses the membership
  check entirely, is exempt from the attribution rule because it has no device
  identity, and belongs to operators, not devices.
- **No signature on an op.** Attribution is enforced at the connection, which
  is as far as it goes without per-device signing keys: a relay holding
  `--may-forward` or the realm token can attribute an op to any device, because
  transitive replication requires exactly that. An op is therefore as
  trustworthy as the least trustworthy replica it passed through.
- **The hash chain catches editing, not forgery.** `chain` is a 64-bit Wyhash
  of (previous chain, payload): fast, and sufficient to show that a record was
  altered in place or that the sequence was cut, which is what accident and
  casual tampering look like. It is not a cryptographic commitment. Anyone who
  can write the file can recompute every chain value from the first record and
  present a consistent forgery, and nothing is anchored outside the file — no
  signature, no witness, no published root. Encryption at rest closes this for
  a holder without the key, because the chain is inside the sealed bytes; an
  operator who holds the key is trusted either way. Treat `verify` as evidence
  of integrity, never as proof of authorship.
- **TLS on the client, none in the server.** `https://` and `wss://` endpoints
  are encrypted and fully verified — chain against the system trust store (or
  `--tls-ca` for a private CA), and hostname against the certificate — so a
  device in the field needs no proxy of its own. `serve` speaks cleartext and
  expects a terminator in front of it; a non-loopback bind is refused unless a
  credential exists, every token is at least 16 bytes, and
  `--insecure-cleartext` states that the route is already private.
- **Encryption at rest covers the oplog.** `hkm sync key set` seals every record
  with XChaCha20-Poly1305, from a key file or an Argon2id-stretched passphrase,
  which covers every document, value, name and membership in the realm. The
  side files stay legible on purpose — `devices.json`, `peers.json`,
  `consumers.json` and `creds.json` hold cursors, device labels, peer
  addresses, group names and credential *hashes*, each with a recovery path
  that has to work when something is already wrong. So a stolen realm
  directory yields no document content and no usable secret, but it does yield
  the shape of the deployment. There is no escrow and no recovery: a lost key
  is a lost realm. And it is encryption at rest, not end-to-end — a server
  operator holds the key.
- **No server-side queries.** There is one index, by document, so a read is not
  a scan of the realm — but it is not query-able: `doc` by id, `pull` by cursor,
  filtered by scope and collection. Reporting belongs in a database the server
  feeds, which is what a consumer group is for.
- **Consumer groups are not a broker.** No replication factor, no leader
  election, no partition rebalancing. They stop a reader's backlog being
  compacted away; durability against a failed disk is `hkm sync watch --follow`
  into a cloned realm on another machine.
- **Live delivery is bounded by the poll interval**, not instant.
- **`json` leaves merge last-write-wins as a whole.** Write to field paths when
  losing a concurrent edit is not acceptable.

The sync engine's own suite is 187 tests (`zig test src/sync/root.zig`; it also
runs as part of `zig build test`), including a shuffled-fold commutativity
check, torn-tail recovery on both file formats, in-place tamper detection,
a flipped byte in a sealed record proved to fail authentication rather than
decrypt, a compaction proved not to quietly drop the encryption, a rekey proved
to preserve every device cursor, each authorisation gate proved to refuse, an
expiry proved to end an already-open session, and a credential revoked through
a second process while a server is running.
