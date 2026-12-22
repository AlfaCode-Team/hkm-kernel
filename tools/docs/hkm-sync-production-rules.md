# Production rules for device synchronisation

What a device-sync deployment has to get right, why each rule exists, and which
side of the line it falls on:

- **[engine]** — `hkm sync` enforces it. You can rely on it, and you should
  know it is there so you do not build a second, disagreeing copy.
- **[yours]** — the engine cannot enforce it. If you skip it, the failure is
  silent, it lands on real data, and it usually lands weeks later.

The order is roughly "cheapest to get wrong first". Engine reference:
[`hkm-sync.md`](hkm-sync.md).

> Every rule below is written against one assumption: **a device sync is a
> distributed database whose nodes are in users' pockets, on networks you do not
> control, with clocks you do not control, running versions you did not ship.**
> Every precaution here is a consequence of that sentence.

---

## 1. Identity

**1.1 A device id is minted once, on the device, and never reused. [engine mints, yours to keep]**
64 random bits, written into `realm.json` at `init`/`clone`. Two replicas
sharing a device id means two different ops share an op id — and the second one
is silently deduplicated away, so a write disappears with no error anywhere.
*Never* copy a realm directory to a second device. Clone it.

**1.2 Restoring a device from a backup requires a new device id, or no new writes. [yours]**
A restored replica's `dev_seq` counter goes backwards, and the ids it then
issues collide with ops it has already shipped. Either `clone` fresh and let it
re-pull, or treat the restored copy as read-only. The engine derives `dev_seq`
from the log rather than a side file precisely so a restore cannot *quietly*
rewind it — but a restore of the whole directory rewinds the log too.

**1.3 A realm id is the fence between data sets. [engine]**
A replica refuses to sync with a server serving a different realm id, before
sending anything. Merging two histories into one log cannot be undone, so this
check is not a convenience.

**1.4 Give every device a name you can act on. [yours]**
`--name` shows up in `hkm sync devices`. "pixel-7 / nurse station 2" is what
makes `hkm sync forget` a decision rather than a guess six months later.

**1.5 Treat the device id as a correlation key, never as an authorisation. [yours]**
It is a self-asserted number in a `hello`. Authorisation comes from the token
and from whatever sits in front of the server, exactly as `Identity.tenantId`
is a hint in the PHP kernel and never authority.

---

## 2. Clocks

**2.1 Order comes from the HLC, never from wall time or arrival order. [engine]**
If a device had seen op A when it wrote B, then `B > A` whatever its clock says.

**2.2 A clock more than five minutes ahead is rejected, not adopted. [engine]**
HLC takes the maximum it has seen. One op stamped with the year 3000 would
otherwise win every conflict on every replica, for ever. The ceiling is
`default_max_drift_ms`; a rejected op reports `ClockDriftTooLarge` and the
sender must fix its clock.

**2.3 Run NTP on servers; do not require it on devices. [yours]**
The engine is built for a phone whose clock is wrong. But a *server* whose clock
is wrong rejects honest ops from correct devices, which looks like a sync
outage. Monitor server clock offset.

**2.4 Never use an op's wall time for a business rule. [yours]**
Not for billing periods, not for "within 24 hours", not for an audit timestamp
you would defend. It is the device's opinion, bounded only by 2.2. Record a
server-side timestamp in a separate field when the time *matters*.

**2.5 Do not make a value's correctness depend on the clock being even. [yours]**
"Latest wins" is a tiebreak, not a semantic. If the business rule is "the
nurse's reading beats the aide's", encode that as data — a role field, two
fields, a counter — not as a race between two clocks.

---

## 3. Data modelling — the part that decides whether merges are lossless

**3.1 Write to field paths, not to document blobs. [yours]**
`set patients p1 vitals.bp.systolic 128` merges per field. Writing the whole
`vitals` object as one `json` leaf merges last-write-wins and *will* lose a
concurrent edit to a sibling field. The engine offers both and makes the cost
visible; choosing is yours.

**3.2 Anything that is counted is a counter, never a register. [yours]**
`inc` is commutative: two offline `+1`s give `+2`. A read-modify-write of a
`set` gives `+1` and loses money, votes or stock. This is the single most
common way a sync deployment loses data, and it is the case Firestore's offline
queue and Atlas's LWW counters both get wrong.

**3.3 Money is integer minor units, in a counter, with the currency beside it. [yours]**
The same rule as the PHP kernel's `Money` value object. Float deltas make a
counter a float for ever, and `0.1 + 0.2` is not 0.3 on two devices in the same
way.

**3.4 Sets are sets; do not emulate one with a register. [yours]**
`sadd`/`srem` union correctly, and an exact tie favours the add — a spurious
member is visible and fixable, a silently dropped one is neither.

**3.5 Never store derived state that two replicas could derive differently. [yours]**
No totals, no "status" computed from other fields, no caches. Derive on read.
Two replicas that each wrote their own derivation produce a document that is
internally inconsistent and that no merge rule can repair.

**3.6 Keep documents small and split by write locality. [yours]**
A document is the unit of materialisation (every op for it is folded). One
document written by forty devices is forty devices' ops in one fold; split by
whoever writes.

**3.7 Choose ids on the device, not on the server. [yours]**
A ULID or a UUID minted offline lets the write happen with no uplink. A
server-allocated id turns every create into a round trip, which is the one
thing an offline-first design must not need.

**3.8 Do not put large binaries in ops. [engine caps at 1 MiB]**
Every replica downloads every op to replay the log. Store media behind a URL in
a field; sync the URL.

**3.9 Do not put a secret in an op. [yours]**
Ops are replicated to every subscribed replica and kept for ever. There is no
"unsend", and `--prune` only drops what the state no longer needs.

**3.10 Avoid a field that is both a scalar and a container. [yours]**
`a` and `a.b` can both exist; the deeper path wins the rendered view and the
scalar is hidden from it. Pick one shape per path and keep it.

**3.11 A scope names a place, never a record. [engine caps the depth; the naming is yours]**
The scope is a dotted path of at most four segments —
`group.project.room.sub-room` — carried in the op's `partition` field, and it is
part of a document's identity: `(scope, collection, doc)`. Name it after a thing
that has members and a lifetime: an organisation, a body of work, a live space.
A scope minted per record (`acme.clinic.visit-91f3`) turns one realm into
thousands of one-document scopes, makes every subscription either too narrow or
`--deep` over everything, and leaves the directory describing rooms nobody will
ever enter twice. If `hkm sync rooms` is growing like a table, that is what has
happened.

**3.12 Prefix matching is on segments, so pick names that cannot be prefixes of each other by accident. [engine]**
`covers("acme", "acme-corp")` is **false**: the engine compares whole segments,
not bytes, which is the whole reason one tenant's token cannot reach another
tenant whose name merely starts the same way. Rely on that, do not re-implement
it with `startsWith` anywhere above the engine, and remember that renaming a
group is not a rename — a scope is part of every identity under it, so the old
documents stay where they were written.

---

## 4. Deletion, tombstones and erasure

**4.1 Deletion is ordered, so resurrection is real. [engine]**
A device that edits a record it had not yet learned was deleted resurrects it
with exactly the fields written after the tombstone. That is the correct answer
for sync, and it means "deleted" is not a terminal state in your UI.

**4.2 Prefer a status field to a tombstone for anything a user can undo. [yours]**
`status = void` merges, is visible in the UI, and matches the
"void-not-delete" rule already used across the kernel's projects. A `docdel`
hides data from the view and is the thing that resurrects.

**4.3 A lossless log and a legal erasure request are in tension. Plan for it. [yours]**
`--prune` drops superseded ops; it is *not* an erasure tool, and a value that is
still current is never pruned. If you must be able to erase a subject's data:
keep personal data in its own collection or scope, be able to issue a
tombstone plus an overwrite, and then prune with `--keep 0` once every device
has acknowledged. Decide this before launch, not during an audit.

**4.4 Never edit or delete records inside `oplog.hkml` by hand. [engine detects]**
The hash chain makes an in-place rewrite detectable, and the server stops
serving at the first broken record. If you need surgery, write new ops.

---

## 5. Durability

**5.1 Leave `fsync` on. [engine, default]**
`sync = .always` fsyncs every append, batches fsync once at the end. `.never`
exists for bulk import and tests, where losing the run is acceptable. A device
that was told a write landed and then lost it is the one failure a sync engine
may not have.

**5.2 A torn tail is normal; corruption is not, and the engine will not quietly repair it. [engine distinguishes and refuses]**
A record whose payload is not all there was never a complete op: that is a torn
tail, it is what a power cut during an append looks like, `hkm sync verify`
exits 0, and the next write trims it.

A record that is **entirely present** and still fails its checksum or its chain
is something else — bit-rot, a bad sector, or a tamper — and everything after it
may be perfectly good history. The engine therefore **refuses to open the realm
for writing at all** (`LogCorrupt`), rather than truncating to the good prefix as
a side effect of whatever command you happened to run. Read-only commands keep
working so you can see what is at stake.

The only repair is truncation, and it is an explicit act:

```
hkm sync verify --dir ./realm            # how many records and bytes are at stake
hkm sync verify --dir ./realm --repair   # discard everything after the damage
```

Restore from a backup first if you have one; it is the only option that loses
nothing. Do not wire a monitor that treats a torn tail and corruption the same,
or you will page somebody for every power cut and ignore the one that matters.

**5.3 Metadata files are written atomically. Do not hand-edit them either. [engine]**
`devices.json` and `peers.json` go through a temp file and a rename. A
half-written `devices.json` loses ack cursors, and a lost ack cursor makes
compaction prune ops a device still needed — silent loss, a week later, on one
phone.

**5.4 Back up with `hkm sync backup`, and practise the restore. [engine does the copy and verifies it; the schedule and the restore drill are yours]**

```
hkm sync backup --dir ./realm /backups/realm-$(date +%F)
```

It takes **no lock and does not open the realm for writing**, so it runs
against a live server — a backup that needed the realm idle would never be
taken. Why that is safe: the oplog is append-only and every record carries its
own length, CRC32 and chain hash, so a copy taken mid-append can end in exactly
one bad way, a final short record. That is the same shape as a crash, and
recovery already stops at the first record that fails and drops the torn tail
(5.2). The worst case for a hot copy is therefore a backup missing the single
op that was in flight — never a corrupt one.

The command does not leave that to the restore: it opens the copy, which parses
every record and re-derives both indexes, truncates a torn tail if it finds one,
and reports the op count it ended with against the source's. What lands on the
shelf is a clean realm, not one that needs repairing under pressure.

`creds.json` is included, so a restored realm keeps working device credentials.
The `lock` file is not: it belongs to the running server, not to the realm.

On an **encrypted** realm (7.13) the copy is encrypted too, because it is a
byte copy — so `backup` needs the key to verify it, which means the check also
proves something worth proving: that the key you hold opens the backup you just
took. Two rules follow. Keep the key somewhere the backups are *not*, or one
lost disk takes both. And a backup taken before a `key rotate` needs the key
that was current when it was taken, so keep an old key exactly as long as you
keep backups written under it.

A backup nobody has restored is a hypothesis; see also 1.2 before restoring
onto a device that will write again.

**5.5 Keep `hkm sync verify` on a schedule. [yours]**
Weekly on servers. It re-derives every CRC and the whole chain from zero, and
it is the only thing that will tell you a disk has been quietly rotting or a
file has been edited.

On an encrypted realm it is strictly stronger: every record carries a Poly1305
tag over its own bytes, its position in the file and the file's salt, so a
flipped byte, a moved record or a record lifted from another realm all fail
authentication rather than merely failing a 32-bit checksum. Because the key is
checked against the header first, a tag failure is reported as tampering and
not as a wrong key.

---

## 6. Compaction and retention

**6.1 Prune only below the horizon. [engine]**
The horizon is the lowest cursor any non-forgotten device has acknowledged. A
device that has not synced since Tuesday must still receive Wednesday's writes —
including the ones since overwritten — or its own fold reaches a different
answer than the server's.

**6.2 Retention is a second, independent guard. [engine, 7 days]**
A realm with one replica has a horizon at the end of its log, so delivery
safety alone would allow pruning the entire history of a store whose selling
point is keeping one. `--keep DAYS` is the floor; `--keep 0` is how an operator
says they meant it.

**6.3 Compaction verifies its own output before adopting it. [engine]**
Every document is materialised from the old log and the new one and the
renderings compared; a mismatch aborts and leaves the original in place. A
compaction that quietly changes an answer is indistinguishable from corruption,
so it is not allowed to be quiet.

**6.4 Forget dead devices, deliberately and by name. [yours]**
One wiped phone that acknowledged nothing pins the horizon at zero for ever, and
the log can never be reclaimed. `hkm sync forget <device>` releases that hold,
keeps its ops, and is reversed automatically if the device ever syncs again.
Review `hkm sync devices` on a schedule; a device that has not been seen in
months is a decision waiting to be made.

**6.5 Watch the log size against the ceiling. [engine warns from 75%; your alert should fire earlier]**
512 MiB by default and `--max-log-mb` to change it, with the whole log read
into memory at open — so the ceiling is also the resident size (8.3a).
`hkm sync stat` prints the percentage; alert at 50%, well before the engine's
own 75% warning, because the fix is a compaction window and that has to be
scheduled. A hot counter is the thing most likely to get you there, because
every delta is kept (that is what makes increments lossless) — give
high-frequency counters their own collection so compaction can work on them
separately.

**6.6 Compact when the realm is quiet. [engine enforces one writer]**
It rewrites the log and re-bases every cursor. The realm lock (8.1) means a
`compact` cannot run against a live server any more — it is refused with
`RealmBusy` — so stop the server, compact, start it again.

**6.7 Retire dead devices before the ceiling does it for you. [yours]**
A realm accepts at most 10,000 registered devices. Every `hello` from an unknown
id registers one, and a registered device's cursor vetoes compaction for ever,
so an unbounded device table is also an unreclaimable log. If you are near the
ceiling, you have dead devices to `forget` (6.4), not a limit to raise.

**6.8 A consumer group is a second floor under the horizon, and that is its whole point. [engine]**
`pruneHorizon` is the minimum of every live device cursor **and** every live
consumer-group offset. A billing job, a webhook relay or a search indexer that
reads with `hkm sync consume --group <name>` therefore cannot have its backlog
compacted away while it is down — which is exactly the failure a reader that
keeps its offset somewhere else *does* suffer, because the log knows nothing
about an offset it was never told. Merely *joining* pins the horizon at zero
until the group's first commit, which closes the window where a brand-new
pipeline's backlog could be reclaimed before it had read it.

*Measured:* a group committed at offset 20, the consumer stopped, 60 more ops
written, `compact --prune --keep 0` run (which reclaimed only the one op below
the horizon the group was holding), then the consumer restarted — it resumed at
20 with no `--from` and received all 59 remaining records.

**6.9 A dead consumer group is as costly as a dead device, and is retired the same way. [yours]**
A group that stopped committing holds the whole log from its offset onward, for
ever. Review `hkm sync consumers` on the same schedule as `hkm sync devices`; a
lag that only grows is a pipeline that is down, not a slow one.
`hkm sync retire <group>` releases the hold and **keeps the record of where it
stopped** — deleting it would throw away the first thing anyone asks after a
backlog was reclaimed. Reading with that name again revives it. A realm holds at
most 256 groups, for the same reason it caps devices.

**6.10 At-least-once plus op ids is exactly-once. Do not build a second dedupe. [engine]**
Records are written out and *then* committed, so a reader that crashes between
the two comes back to the same records. Applying a record twice is recognised by
its op id `(device, dev_seq)`, counted as a duplicate, and not applied. A commit
that ran first would have turned a crash into silent loss, which is why the
order is the way round it is.

---

## 7. Security

**7.1 A non-loopback bind has three conditions, and the engine refuses unless all three hold. [engine refuses otherwise]**
`serve` will not bind anything but loopback unless

* a credential exists — a realm token, a scope token, or a device credential;
* every token is at least `min_public_token_len` (16) bytes, so `--token dev`
  cannot guard a public port. Nothing here rate-limits a guess, so the token
  is the whole defence; and
* `--insecure-cleartext` is passed, acknowledging that the port carries
  cleartext.

Each refusal is a distinct error with its own fix: `RefusingOpenBind`,
`RefusingWeakToken`, `RefusingCleartextBind`. An open sync port is
unauthenticated write access to every document in the realm.

**7.2 The server speaks no TLS. Terminate it upstream and bind loopback. [engine refuses to pretend otherwise]**
`std.crypto.tls` ships a client and no server, and terminating TLS properly
means certificate renewal, ALPN and OCSP — work that belongs to nginx, Caddy or
a mesh sidecar, not here. The intended production shape is therefore:

```
device ──TLS──▶ nginx (stream, 443) ──cleartext──▶ hkm sync serve 127.0.0.1:9777
```

Bound to loopback this needs no flag and no acknowledgement, because nothing
off the host can reach the cleartext port. `--insecure-cleartext` exists for
the one legitimate variant — a private subnet, VPN or pod network that is
already encrypted — and it is spelled that way so it has to survive a
deployment review. The startup log says, every time, what is in front of the
port.

**7.3 The CLIENT does speak TLS, and verifies by default. [engine]**
A device in the field has no proxy in front of it, so the client half does TLS
itself. An `https://` or `wss://` endpoint is encrypted and **fully verified**:
the chain against the system trust store, and the hostname against the
certificate. All three transports — line, the HTTP bridge, WebSocket — run
inside it.

| Endpoint | TLS | Default port |
|---|---|---|
| `https://host`, `wss://host` | yes, verified | 443 |
| `http://host`, `ws://host` | no | 80 |
| `host`, `host:port` | no | 9777 |

The unscheme'd spellings mean exactly what they always did, so no existing
script changed behaviour. Two escape hatches exist and both are named for what
they cost: `--tls-self-signed` accepts a self-signed certificate, and
`--tls-insecure` encrypts while verifying nothing — which any attacker who can
answer the DNS query defeats. Neither belongs in a deployment.

**7.3a For a private CA, pin to it rather than weakening verification. [engine]**
`--tls-ca <file>` trusts that PEM *instead of* the system store. Hostname
checking still applies and the chain must still validate, so this is
**stronger** than the default: the set of issuers that can mint a certificate
for the realm shrinks from every CA the OS ships to the one you run. Reach for
this, never `--tls-insecure`, when the certificate is internal.

**7.3b Per-device credentials are how a lost device is dealt with. [engine]**
A shared token cannot be revoked for one holder: rotating it locks out every
device at once, and nothing says which device leaked it. `hkm sync cred issue
<id>` mints one secret for one device, independently revocable.

```
hkm sync cred issue ward-tablet --scope acme.clinic --name "ward tablet 3"
hkm sync cred issue reporting --scope acme --read-only
hkm sync cred revoke ward-tablet
hkm sync cred ls
```

What it stores is SHA-256 of a 32-byte random secret, in `creds.json` — a
server-local file, **never in the oplog**, because the oplog replicates to
every device and putting verifiers in it would hand every phone the material
for every other phone. The secret is shown once, at issue.

Six properties worth knowing:

* `--read-only` is a property of the *credential*, enforced whether or not
  `--require-membership` is on. A viewer credential does not become a writer
  when that flag comes off.
* `--device <id>` pins a credential to one device id, so a copied secret does
  not work from anywhere else.
* `--expires-in <30d|12h|3w>` is the control that works when nobody is paying
  attention — see 7.3c.
* A credential **writes only its own device's ops** unless issued
  `--may-forward` — see 7.3d.
* A revoke takes effect on a **running** server — the file is re-read when it
  changes, checked once per connection. No restart, which matters because the
  moment you need to revoke is the worst moment to revoke.
* A credential never grants realm authority, however wide its scope. The realm
  token bypasses the membership gate and is what a consumer group requires,
  because it is the operator's own credential; "give this phone the whole
  realm" must not silently also mean "let it skip membership".

Revoked credentials are kept, not deleted, so an id can never be reissued to a
different device and inherit the old one's place in an audit trail.

**7.3c Give a credential an expiry, and rotate rather than reissue. [engine enforces both ends]**
Revocation needs somebody to notice. The returned laptop, the contractor's
tablet, the demo phone at a conference — nobody revokes those, because nothing
happens to remind them to. An expiry is the one control that still works when
no one is watching, which is exactly when it is needed.

```
hkm sync cred issue contractor-tablet --scope acme.clinic --expires-in 30d
hkm sync cred renew contractor-tablet --expires-in 90d   # same secret, new date
hkm sync cred rotate contractor-tablet                   # new secret, same id
hkm sync cred ls                                         # shows EXPIRED and what is left
```

* It is enforced at the hello **and on every subsequent operation**, reads
  included. An expiry checked only at the handshake is one a device outlives by
  never reconnecting — and a device whose access has been withdrawn is exactly
  the device that would not reconnect. A long-lived WebSocket that said hello
  before the expiry starts being refused the moment it passes.
* The refusal is named: `credential_expired`, not `unauthorised`. A device told
  "token rejected" sends somebody looking for a network fault; a device told
  its credential expired sends somebody to issue a new one. It reveals that the
  presented secret was once valid, which is information — but only to the party
  already holding the 32 bytes, and nothing is said about its scope, label or
  device.
* **`renew` is not `revoke`.** `renew` moves the date and keeps the secret, so
  the device is not visited; it works on a credential that has already lapsed,
  which is the common case, because the way you find out an expiry exists is
  that something stopped working. A revoked credential is *not* renewed back
  into service — revocation means the secret is out of circulation, usually
  because the device is, and a date change must not undo it.
* **`rotate` is the answer to a leak.** It mints a new secret for the same
  credential, keeping the id, scope, device pin, read-only flag and expiry.
  `revoke` + `issue` cannot do this, deliberately: a revoked id stays spoken
  for, so whatever was written against that id in an audit trail still reads
  true. The old secret dies the instant `rotate` returns.
* An expiry is an absolute wall-clock millisecond, so it is only as good as the
  server's clock. A clock that jumps backwards past an expiry accepts that
  credential again. That is the reason revocation exists as well, and the
  reason a server wants NTP.

`hkm sync serve` says on every start how many credentials have expired, and
`cred ls` labels them `EXPIRED` ahead of `read-only`, because that is the state
that explains a device which has quietly stopped syncing.

**7.3d A credential writes only its own device's ops. [engine refuses otherwise]**
An op carries the device that wrote it, and nothing used to check that against
the connection pushing it. Any authenticated connection could push ops
attributed to any device id. Two consequences, the second worse than the first:

* forged authorship — the history says a write came from a device that never
  made it; and
* **a silent denial of service.** An op's identity is `(device, dev_seq)`, so
  writing in another device's name consumes sequence numbers that device's own
  writes will later be de-duplicated against and dropped as "already seen" —
  while that device is told each one landed, and drops them from its outbox.

So a **device credential** may push only ops whose device is the one it said
hello as. `not_your_op` otherwise, and a mixed batch is refused whole before
anything is appended, so the sender never has to work out which half landed.

Relays are the legitimate exception, and transitive replication depends on
them: `hkm sync now` offers a peer *everything it has*, including ops that
reached it from a third replica. Two ways to be one:

* the **realm token** — unaffected by this rule, because it is a shared secret
  with no device identity to confine it to. This is what a server-to-server
  replica presents, and that case had to keep working;
* `cred issue <id> --may-forward` — off by default, for a relay that should not
  hold the realm token.

Partition tokens are also unaffected, for the same reason as the realm token:
no device identity, nothing to confine. The rule applies to the thing that
*has* a device identity, which is the per-device credential.

**7.4 A scope is only a boundary if a token backs it. [engine enforces the token and the membership list; the plain scope field is not a control]**
Five different things get called "the scope boundary", and only the last three
are access control.

* *Filtering.* A filtered pull never **sends** another scope's ops, rather than
  sending them and hoping the client discards them. `--deep` widens that to a
  whole subtree; without it a pull sees exactly the scope it named. `[engine]`
* *Identity.* A document is `(scope, collection, doc)`. Two scopes holding the
  same collection and document id are two different documents and do not fold
  into each other. `[engine]`
* *Authorisation, gate one: the token.* **The client chooses the scope it
  names.** Filtering and identity are both correctness properties; neither stops
  a device simply asking for someone else's scope. What stops it is holding a
  token that grants only its own subtree:

  ```
  hkm sync serve --dir ./realm \
      --partition-token tenantA:$TENANT_A_SECRET \
      --partition-token tenantB:$TENANT_B_SECRET
  ```

  A connection that authenticated with a scope token may read, pull and push
  **only** inside that subtree; everything else is answered `out_of_scope`. A
  push is refused whole if any one op in it falls outside the scope, so a sender
  never has to work out which half landed. The grant covers everything beneath
  it — a token for `tenantA` reaches `tenantA.clinic.triage` — and the match is
  on segment boundaries, so `tenantA` does not reach `tenantA-archive` (3.12).
* *Authorisation, gate two: the credential's own limit.* A connection that
  authenticated with a **device credential** carries that credential's scope in
  place of a shared token's, and if it was issued `--read-only` every write is
  answered `read_only_credential` — independently of `--require-membership`
  (7.3b).
* *Authorisation, gate three: membership.* `serve --require-membership` adds a
  per-**device** check on top of the token: the device must appear in the
  directory's member list for that room, and its role decides whether it may
  write. An `owner` or `editor` may write; a `viewer` is answered
  `read_only_member`; a device in no list at all is answered `not_a_member`.
  Roles inherit downward — editor of `acme.clinic` is an editor of every room in
  it — and the strongest role wins when a device is listed more than once.
  Writes to the directory *itself* (`_group`, `_project`, `_room`, `_member`)
  need `owner`, so an editor cannot grant itself more than it has.

The realm-wide `--token` still grants everything, which is what a
single-tenant realm, `hkm sync clone` and server-to-server sync want. Set one
or the other deliberately: a realm with scope tokens and no realm token has
no way in for an administrator, and a realm with both means the realm token is
a master key.

**The realm token bypasses membership, and that is what makes the rollout
possible.** A connection holding the realm-wide `--token` — and a realm with no
authentication configured at all, which is a loopback single-user realm — is
never membership-checked. The gate applies to scope-token connections, which is
where it is needed. So turn it on in this order: declare the groups, projects
and rooms and grant the devices *first*, over the realm token or from an
administrator's own replica; let that reach the server; and only then restart
with `--require-membership`. The directory is data, so an empty directory plus
the flag refuses every scope-token device in the realm, which `serve` warns
about at startup — `no groups exist yet — every scoped token is refused until
one does` is the one line to read before walking away.

The bypass is also the thing to be deliberate about: if the realm token is
handed to devices, membership buys you nothing, because every device will hold
the key that skips it. Issue scope tokens to devices and keep the realm token
for operators and for server-to-server sync.

**7.5 One realm per isolation boundary. [yours]**
Do not serve two tenants from one realm and rely on scopes alone. A realm is
a process, a file and a failure domain; sharing one shares all three. This
mirrors the kernel's "a plugin rebinding `DatabasePort` per request must bind
into the request-scoped container" rule — isolation that is only a filter is
isolation one bug away from gone.

**7.6 Compare secrets in constant time. [engine]**
Tokens are compared without leaking a prefix match, and a rejected `hello` does
not say whether the token was missing or wrong. Keep that property in anything
you build in front.

**7.7 Name the browser origins, or no browser gets in. [engine refuses by default]**
WebSocket is **not** subject to the same-origin policy, and a loopback realm
needs no token by design. Those two facts together mean any page a user visits
could otherwise open a socket to `127.0.0.1:9777`, become a replica and read and
write everything in the realm. A browser always sends `Origin` and a native
client never does, so the engine refuses any upgrade request that carries one
unless the origin was named:

```
hkm sync serve --origin https://app.example.com
```

`--origin "*"` allows any, and is for a development machine and nothing else.

**7.8 Give the port an idle deadline. [engine, 120s default]**
Connections are counted at accept, before authentication. Without a deadline,
opening `max_connections` sockets and sending nothing — no token, no `hello` —
locks every real device out of the realm for as long as the attacker keeps them
open. The engine closes a silent connection after `idle_ms` (default 120s), and
after a tighter 10s if it has not said `hello` yet. `--idle <seconds>`, and `0`
turns it off, which is not a setting for a port anyone else can reach.

**7.9 Client WebSocket frames must be masked. [engine refuses unmasked]**
RFC 6455 requires it, and the requirement is not cosmetic: unmasked client
payloads are what let a malicious page steer bytes through a confused proxy and
have them read as a second HTTP request. Compression (`permessage-deflate`) is
deliberately not implemented.

**7.10 Bound everything a stranger can make you allocate. [engine]**
Max line (8 MiB), max frame (16 MiB), max value (1 MiB), max ops per batch
(1000), max connections (512), max long-poll hold (50 s). Lower them if your
devices are smaller than that; do not raise them to make a bad client work.

**7.11 Rate-limit in front, per device. [yours]**
The engine will cheerfully accept a thousand ops a second from one phone. The
kernel's `throttle` route filter exists for exactly this shape of problem.

**7.12 Replay is harmless; forgery is not. [engine / yours]**
Re-sending ops is the normal case and is deduplicated by op id. But an op's
*author* is self-asserted: a device holding the shared token can write ops
claiming any device id. If attribution has to be trustworthy, sign ops at a
layer above and verify before applying.

**7.13 Encrypt the oplog at rest, and know exactly what that covers. [engine; the key is yours to keep]**
`hkm sync key set` encrypts the oplog with XChaCha20-Poly1305. That is every op,
and so every document, every value, every collection and document name, and the
whole directory — groups, projects, rooms and memberships are ops too.

```
hkm sync key new /etc/hkm/realm.key          # 64 hex characters, mode 0600
hkm sync key set  --key-file /etc/hkm/realm.key
hkm sync key show --key-file /etc/hkm/realm.key
hkm sync key rotate --key-file old.key --new-key-file new.key
export HKM_SYNC_KEY_FILE=/etc/hkm/realm.key  # so serve and every command find it
```

A passphrase works too — `--passphrase-env VAR` or `--passphrase-file` —
stretched with Argon2id, whose cost is recorded in the file so the defaults can
be raised later without orphaning existing realms. **There is no
`--passphrase <value>`**: a passphrase on the command line is in the shell
history and in `ps` output for every user on the machine, and a key that has
been in `ps` is not a key. The *variable* is named instead, and read at the
last moment — but note what that does and does not buy: on Linux a process's
environment is readable through `/proc/<pid>/environ` by the same user and by
root, so `--passphrase-env` protects the passphrase from the shell history and
from other users, not from somebody who is already that user. A key file with
mode 0600 is the better default on a server; the environment variable is for a
container that injects secrets that way.

What is *not* encrypted, stated plainly so nobody has to guess:

| file | holds | encrypted |
|---|---|---|
| `oplog.hkml` | every op: documents, values, names, the directory | **yes** |
| `realm.json` | realm id, this replica's device id, format version | no |
| `devices.json` | device ids, labels, acknowledgement cursors | no |
| `peers.json` | peer addresses and cursors | no |
| `consumers.json` | consumer group names and offsets | no |
| `creds.json` | credential ids, labels, scopes, SHA-256 hashes | no (hashes, not secrets) |

So: a stolen realm directory yields **no document content** without the key,
and no usable credential either way — but it does yield the shape of the
deployment. Every one of those side files has a recovery path that has to work
when something is already wrong, and an operator who has lost the key still
needs to see which devices a realm knew about. If your device labels or
consumer group names are themselves sensitive, that is a reason for separate
realms, not a reason to expect this to hide them.

Five things that bite:

* **A mismatch is an error both ways round.** An encrypted realm opened with no
  key is `KeyRequired`; a *cleartext* realm opened with a key is
  `NotEncrypted`. The second direction is the one that matters — a command that
  passes a key believes its writes are being encrypted, and quietly appending
  cleartext would make that false with nothing to show it. Changing a realm
  from one to the other is only ever `hkm sync key set` / `key clear`, never a
  side effect of opening it.
* **The wrong key is named as the wrong key**, from a key check value in the
  header, before a single record is read. So a tag failure *after* a correct
  key check means what it says: the file was edited. `hkm sync verify` reports
  that as tampering, not as a crash.
* **An encrypted record costs 44 bytes more than a cleartext one**, and the log
  ceiling counts bytes on disk. On small ops that is not a rounding error:
  measured, 200 single-field writes took 18,724 bytes cleartext and 27,556
  sealed — **+47%**, so a realm of small ops reaches the 512 MiB ceiling about a
  third sooner. (Wall-clock cost is in the noise: the same 200 writes took 0.79 s
  cleartext and 0.80 s sealed, because an append is dominated by the fsync.) A realm close to its ceiling cannot be
  encrypted in place — `key set` refuses with the original untouched rather
  than failing part way. Compact or raise `--max-log-mb` first.
* **Replication is not encryption.** A key protects one realm's file, not the
  protocol and not the peer: ops cross the wire in cleartext under whatever TLS
  is in front, and `hkm sync clone` writes a **cleartext** replica unless that
  clone is given a key of its own. An encrypted server with a dozen plain
  replicas is encrypted at rest on one machine out of thirteen. Decide per
  replica, and check with `hkm sync key show` rather than assuming it inherited
  anything.
* **A backup is encrypted because it is a byte copy**, and is worthless without
  the key. Store the key somewhere the backup is not, or one lost disk takes
  both. A backup taken before a `key rotate` needs the key that was current
  when it was taken.

This is encryption at rest, not end-to-end: a server operator holds the key and
reads everything. Full-disk encryption underneath is still worth having — it
covers the side files and the swap — and a realm still does not belong in a
world-readable path.

**7.14 Membership is an identity check on a handset, not on a person. [engine, and know its limit]**
A device id is the only identity the engine has, so a member list answers "may
this handset into this room", never "may this person". A handset handed to
someone else carries its membership with it. Membership stops an honest device
from reading the wrong room; it is not a substitute for the kernel's
`SecurityGateway` in front of anything that faces users.

How far a device id can be trusted now depends on how the connection
authenticated, and the three cases are different:

* a **device credential** writes only its own device's ops (7.3d), and
  `--device` additionally pins which device id may present it. Pin it and the
  id is as trustworthy as the secret;
* an **unpinned credential** still confines a device to writing under the id it
  said hello as, so it cannot forge another device's writes — but it chose that
  id itself, so the id identifies a connection rather than a handset;
* the **realm token** and **partition tokens** are shared secrets with no device
  identity at all. Whoever holds one may claim any id. That is deliberate — it
  is what lets a relay forward a third replica's ops — and it is why the realm
  token is the operator's credential and not a device's.

None of this is a cryptographic signature on the op itself, so attribution
through a relay is still a matter of trusting the relay. See the omissions at
the foot of this document.

**7.15 The directory is ordinary data, so it is as readable as the scope it sits in. [engine]**
Groups, projects, rooms and member rows are CRDT documents in the same log,
which is what makes them work offline and merge rather than last-write-wins. The
consequence is that anyone who may read a scope may read who else is in it, and
every grant and revocation stays in the history after the access is gone — an
audit trail by construction, and a disclosure if your room names or member lists
are themselves sensitive. Put those in separate realms, not separate rooms.

**7.16 Presence tells a caller who is online. [engine, deliberately narrow]**
`who` answers with the devices connected in a scope and the transport each is
using, and is filtered by the same gates as everything else — a scope-token
connection sees its own subtree and nothing above it, and an empty `scope` means
"my own granted subtree" rather than "the whole realm". It is runtime state and
is never written to the log: a permanent history of every connect and
disconnect would be mostly noise, and compaction could not drop it.

**7.17 A consumer group needs the realm token. [engine refuses otherwise]**
`consume` and `commit` are refused as `not_permitted` without it, because
creating a group is the power to stop a realm's log ever shrinking (6.8), and a
group reads the whole realm rather than one scope. A pipeline should also say
`hello` with the all-zero device id: it is a *reader* of the realm, not a
replica of it, and a registered device would pin the horizon on top of the
group's own offset and never move it.

---

## 8. Running it

**8.1 One process per realm, supervised. [engine enforces the lock]**
A writable realm takes an exclusive advisory lock on `<dir>/lock` for its
lifetime. A second `hkm sync serve`, or any ordinary `hkm sync set`, against the
same directory is refused with `RealmBusy` instead of silently overwriting the
first writer's ops — which is what used to happen, with **both** writers told
their write had succeeded. Read-only commands (`stat`, `log`, `verify`,
`devices`, `get`, `ls`) take no lock and work against a live realm.

Two things still need you:

* A filesystem with no advisory locks (some network mounts) cannot enforce it.
  The server prints `this filesystem has no advisory locks — nothing stops a
  second writer` at startup. Treat that line as a blocker, and see 8.8.
* Declare the process in the kernel's `servers[]` so it is supervised like every
  other long-running process, implement `ServerContract`, and keep real work out
  of `stop()` — it runs from a signal handler. The engine's own `SIGTERM`/`SIGINT`
  handling does exactly that: the handler sets one flag and a separate task
  closes the listeners, so a stop finishes what is in flight instead of dying
  mid-reply.

**8.2 Use `BOOT_CACHE=1` and the other kernel deployment rules where the kernel is involved. [yours]**
The sync engine is a Zig binary with no PHP in the path, but the *project* that
reads from it is a kernel app and the kernel's deployment rules still apply.

**8.3 Monitor nine numbers. [yours]**
From `hkm sync stat`, `devices`, `consumers` and `cred ls`: op count, log bytes
**as a percentage of the ceiling**, cursor, prune horizon, the oldest
`last_seen` across non-forgotten devices, the worst consumer-group lag, the
number of distinct scopes holding data, and the count of credentials that have
expired or are about to. The ninth is the one that explains a support ticket
that reads like a network fault: a device that stopped syncing on a date
somebody set a month ago. `hkm sync serve` also states on every start whether
the oplog is encrypted — alert on that line changing, because the only thing
that changes it is somebody running `key clear`. A horizon
stuck at zero and a log that only grows are the two leading indicators of every
compaction problem in this document; `stat` names the likely holder when the
horizon is zero, which is usually one dead device or one group that joined and
never committed. A scope count that climbs like a row count means a client is
putting a record id where a room name belongs (3.11).

**8.3a The log ceiling is a cliff, and it is also the memory bill. [engine warns from 75%; the headroom is yours]**
The whole oplog is read into memory at open and kept there, so `max_bytes` is
simultaneously a disk limit and this replica's resident size. Past it an append
is **refused** with `LogFull` — writes stop, they do not slow down.

`--max-log-mb <n>` sets it; the default is sized for a device, not a host. From
75% both `serve` and `stat` warn and name the two fixes (`compact --prune`, or
a higher ceiling). `stat` always shows the percentage, which is the number to
put on a dashboard: at the ceiling a realm is down, and the only clue
beforehand is a figure that has been climbing for weeks.

**8.4 Alert on the error codes, not on the exit status alone. [yours]**
`unauthorised` in volume is an attack or a bad rollout. `realm_mismatch` is a
device pointed at the wrong server — which is a *good* refusal, and a sign
somebody's configuration is wrong. `ClockDriftTooLarge` is a fleet clock
problem. `anonymous_readonly` means something tried to write as a probe.

**8.5 Keep the poll interval and the proxy idle timeout in the right order. [yours]**
The long poll holds for up to 50 s by default, below the usual 60 s proxy
timeout, so the *server* decides when a connection goes quiet. If your proxy is
stricter, lower `max_wait_ms`; if you raise it past the proxy, every live
subscription dies at the middlebox and reconnects in a loop.

**8.6 Back off on reconnect, and jitter it. [yours]**
A thousand devices that lost a server reconnect together. The engine does not
retry for you; whatever drives `hkm sync now` must.

**8.7 Sync on a schedule *and* on events, not only on open. [yours]**
Push first, then pull — the order the engine uses, so an interrupted connection
has already made the device's own writes safe.

**8.8 Keep realms off network filesystems. [yours]**
`fsync` semantics and advisory locking on NFS/SMB are not what the durability
rules above assume.

**8.9 One port serves three protocols, and the first byte decides. [engine]**
A line beginning `{` is the newline-delimited protocol; an HTTP request that
names `Upgrade: websocket` *in the header's value*, with a key, gets a `101`;
any other HTTP request goes to the bridge (`POST /sync`, `GET /healthz`). There
is no flag to pick one and no second port to open. `serve --no-http` turns the
third off for a realm that should only ever be reached by its own devices —
`/healthz` goes with it, so point the health check at a TCP connect instead.
Everything an operator has to get right is unchanged by the choice: the same
token, the same gates, the same ceilings, the same `--origin` allow-list, and
`Cache-Control: no-store` on every bridge response because a cached sync answer
is a document served to a device after it changed.

**8.10 Reconcile over HTTP, stay live over a WebSocket — in that order. [engine does it; the policy is the point]**
The two jobs a device has are not the same shape. *Catching up* after time
offline is bounded, resumable work: every page is a request with an answer, the
cursor is stored after each page, and a link that dies halfway costs one page.
Forcing that through a long-lived socket makes it strictly worse, because the
socket has to survive the whole catch-up and on a phone changing cells during a
week's backlog it will not. *Staying live* is unbounded, latency-sensitive and
mostly silence, which a request/response transport serves badly and a socket
serves perfectly. `hkm sync watch` — and `client.syncAndFollow` under it — does
exactly that, on the same protocol and the same cursors, so neither half is
load-bearing for correctness.

Both fallbacks matter and both are deliberate. If the *upgrade* fails, the
client stays on HTTP long polling rather than giving up, because the usual
reason an upgrade fails is a middlebox and a device that gives up there never
syncs again. If the *bridge* is missing — a server started `--no-http` — the
reconcile falls back to the line protocol, because the catch-up is the half a
device cannot skip: without it the device is live and wrong. `watch` reports
which transport each phase used; log it, because "live over HTTP long polling"
is a middlebox you have not found yet.

**8.11 Hold a socket for a room that is busy, not for every room. [yours]**
`watch --live-above N` reconciles, then holds the live socket only while at
least N devices are online in that room, and otherwise reconciles on a schedule.
A room with one device in it does not need a socket — there is nobody to be live
*with* — and on a fleet of thousands of mostly-idle devices that one flag is the
difference between a connection table that fits and one that does not.

---

## 9. Schema and version evolution

**9.1 Old devices will send you last year's shapes. [yours]**
A phone can be offline for months and then push. Every field you add must be
optional, every field you remove must be tolerated, and no reader may assume a
document has a field just because the current app writes it.

**9.2 Never repurpose a field path. [yours]**
`status` meaning one thing in v3 and another in v5 cannot be told apart in a
merged document, because both ops are legitimate and ordered. Add a new path.

**9.3 Do not rename a collection or a document id. [yours]**
There is no rename; a rename is a new document plus a tombstone, and old devices
keep writing to the old one. Decide names once.

**9.4 A format bump is refused, not guessed. [engine]**
A record or a realm from a newer format version is rejected with
`UnsupportedFormatVersion` rather than half-read. Roll servers before devices.

**9.5 Canonicalise `json` leaves, or stop comparing them. [engine canonicalises]**
Object keys are sorted on the way in, so two senders spelling the same object
differently produce the same leaf. Anything you build that constructs `json`
leaves outside the engine must do the same.

---

## 10. Testing a sync deployment

**10.1 Test the merge, not the mechanism. [engine does this; do it for your schema too]**
Fold the same ops in several orders — reversed and shuffled — and assert the
same document. A merge rule that depends on fold order is the defect this whole
design exists to prevent. The engine's suite does it with a seeded shuffle; your
schema deserves the same test.

**10.2 Test the offline-conflict case explicitly, with the real binary. [yours]**
Two replicas, both written while disconnected, then synced in both orders. Assert
the counter is the *sum*. "Type-checks clean" is not evidence; neither is a unit
test with a fake transport.

**10.3 Inject crashes, not just errors. [engine covers the log; cover your layer]**
Append junk to a log and reopen it. Kill a server mid-push. Both are tested in
the engine; the question for you is what your app does with the half-synced
state afterwards.

**10.4 Run a restore drill before you need one. [yours]**
Copy, `verify`, open, read a document, and check 1.2 applies.

**10.5 Rehearse compaction on a copy. [yours]**
`--prune --keep 0` on a copy of production, then diff every document against the
original. The engine self-checks, and a second opinion on real data costs an
afternoon once.

**10.6 Prove the gates refuse, with a real server and a real token. [yours]**
Three devices and one running `serve --require-membership`: one with a scope
token for a neighbouring scope (expect `out_of_scope`), one with the right token
but no membership (expect `not_a_member`), one a `viewer` (expect a successful
read and `read_only_member` on the write). Then the near miss: a token for
`acme` asking for `acme-corp`, which must be refused — that one is a segment
test the first two will not exercise. A gate that was never watched refusing is
a gate you are assuming.

**10.7 Prove the backlog survives the pipeline being down. [yours]**
Register a consumer group, commit an offset, stop the consumer, write a few
hundred ops, run `compact --prune --keep 0`, then start the consumer again and
assert it receives every op it had not committed. This is the claim the whole
feature makes, and it is one script.

---

## The pre-launch checklist

```
Identity      every device cloned, never copied; names set; restore plan written
Modelling     counters for everything counted; money in minor units; no derived state;
              field paths not blobs; ids minted on the device
Scopes        rooms named after places, not records; depth stable; no startsWith
              re-implemented above the engine
Deletion      status field for user-undoable; erasure plan decided
Durability    fsync on; hkm sync backup scheduled AND a restore rehearsed; verify on a
              weekly schedule; monitor distinguishes a torn tail from LogCorrupt
Compaction    retention window chosen; dead-device review scheduled; log-ceiling
              percentage on a dashboard and alerting below 75%; --max-log-mb set
              deliberately on servers; device count well below the 10,000 ceiling;
              consumer-group lag reviewed on the same schedule; dead groups retired,
              not deleted
Security      TLS terminated upstream and the server bound to LOOPBACK (no
              --insecure-cleartext unless the route is genuinely private); every
              token >= 16 bytes; devices dial https:// and verify (no --tls-insecure
              anywhere; --tls-ca for a private CA); per-device credentials issued
              rather than one shared token, and a revoke rehearsed against a RUNNING
              server; scope on every write; scope TOKENS issued if two tenants share
              a realm; realm token kept off devices if membership is to mean
              anything; directory declared BEFORE --require-membership is turned on;
              browser origins named (--origin); idle deadline left on; one realm per
              tenant; rate limit in front; disk encrypted
At rest       oplog encrypted (hkm sync key set) and `hkm sync stat` confirms it;
              key stored where the BACKUPS are not; key backed up somewhere a
              lost disk does not take with it (a lost key is a lost realm); no
              --passphrase on any command line, ever; HKM_SYNC_KEY_FILE set in
              the unit file so serve cannot start without it; a key rotation
              rehearsed, and the old key kept exactly as long as backups written
              under it
Credentials   every credential that is not a permanent fixture given
              --expires-in; relay credentials the ONLY ones with --may-forward;
              --device pinning used wherever the device id is known; rotate
              rehearsed as the answer to a leak, revoke as the answer to a loss;
              `cred ls` reviewed on the same schedule as the dead-device review
Operations    one supervised process per realm; realm lock confirmed working at
              startup; eight metrics monitored; poll interval below the proxy
              timeout; reconnect backoff with jitter; SIGTERM stop tested;
              health check pointed at a TCP connect if --no-http; the transport
              each watch phase actually used is logged
Evolution     every field optional; no repurposed paths; servers roll before devices
Testing       shuffled-fold test for your schema; offline-conflict test with the
              real binary; crash injection; restore drill; compaction rehearsal;
              a consumer group's backlog proved to survive the pipeline being down
```

---

## What this engine does not promise

Said plainly, because a precaution you cannot take is worse than one you skipped:

- no TLS **in the server**. The client half verifies properly (7.3), but
  `serve` speaks cleartext and expects a terminator in front of it. There is no
  certificate handling here at all, and none planned: that is nginx's job;
- encryption at rest covers the **oplog only** (7.13). The side files —
  `devices.json`, `peers.json`, `consumers.json`, `creds.json` — stay legible:
  cursors, device labels, peer addresses, group names and credential hashes. No
  document content and no usable secret, but the shape of the deployment;
- **no signature on an op.** Attribution is enforced at the connection (7.3d),
  which is as far as it can go without per-device signing keys: a credential
  cannot write in another device's name, but a `--may-forward` relay or a
  realm-token holder can, because transitive replication requires it. So an op
  is as trustworthy as the least trustworthy replica it passed through. Making
  it better means Ed25519 per device, public keys in the directory, and a
  signature on every op — a change to the op format and a trust-bootstrap
  problem, and it is not here;
- **no expiry on the realm token or on a partition token.** Those are shared
  secrets in the server's configuration; rotating one is a restart and locks
  out every holder at once. `--expires-in` is a per-device credential thing
  (7.3c), which is the point of per-device credentials;
- no end-to-end encryption, so a server operator holds the key and reads
  everything (7.13);
- **no key escrow, and no recovery.** A lost key is a lost realm. That is what
  encryption at rest means, and it is why `key new` refuses to overwrite a key
  file;
- no server-side queries or aggregation (there is one index, by document, and it
  is not query-able);
- no push notifications to a sleeping phone;
- no multi-process writers on one realm — the lock now refuses the second one
  rather than letting it corrupt the first — and no cross-realm transactions;
- no automatic retry or backoff — the caller drives syncing;
- bounded by a realm that fits in memory (512 MiB of log by default);
- live delivery within a poll interval, not instantly;
- no broker. Consumer groups are a committed offset per named reader inside one
  realm's log — no replication factor, no leader election, no partition
  rebalancing. They stop a reader's backlog being compacted away; they are not
  durability against a failed disk. That comes from `hkm sync watch --follow`
  into a cloned realm on another machine, which is a whole second durable log.
  Say "a commit log with consumer groups", not "Kafka".

Each of those is a deliberate omission rather than an oversight, and each one is
a thing Firebase or Atlas Device Sync will do for you in exchange for your data
living in their account. The trade this engine offers is the opposite one: your
history, in your directory, in a format you can read, with the losing write
still in it.
