# Edge federation — integration notes

`src/sync/edge.zig` lets several `hkmsync` servers hold one realm and reconcile
with each other, so a device can sync against the nearest one and still
converge. This file says how to wire it, what the measurements mean, what is
broken underneath it in files this work does not own, and what was not tested.

Test the module on its own with `zig test src/sync/edge.zig`.

---

## 1. Public API

```zig
// Topology — the shared member list, persisted as <realm>/federation.json
pub const Role = enum { primary, replica, mesh };
pub fn linked(a: Role, b: Role) bool;                    // false only for replica–replica
pub const Member = struct { name, region, role, endpoint, credential: []const u8 ... };
pub fn dials(from: Member, to: Member) bool;             // who dials whom, same answer on both ends
pub const Topology = struct {
    pub fn init(allocator, self_name, members: []const Member) !Topology;   // copies, validates
    pub fn deinit(*Topology) void;
    pub fn selfIndex(*const Topology) usize;
    pub fn render(*const Topology, allocator) ![]u8;
    pub fn parse(allocator, text) !Topology;
    pub fn save(*const Topology, allocator, io, dir) !void;                 // atomic
    pub fn load(allocator, io, dir) !Topology;
};

// Runtime credentials — never persisted
pub const TokenFor = struct { member: []const u8, token: []const u8 };

// Nearest-peer hint
pub fn rankForRegion(members, region, out: []usize) []usize;
pub fn probe(allocator, io, endpoint, token) !u64;                          // microseconds
pub fn nearest(allocator, io, members, region, tokens, max_probes) Choice;
pub fn renderHint(allocator, *const Topology) ![]u8;                        // no credential labels

// Reconciliation
pub const Options = struct { max_concurrent = 4, interval_ms = 30_000,
                             base_backoff_ms = 1_000, max_backoff_ms = 300_000, tick_ms = 1_000 };
pub const Federation = struct {
    pub fn init(allocator, io, store: *Store, store_lock: *Io.Mutex,
                topology: Topology, tokens: []const TokenFor, options: Options) !Federation;
    pub fn deinit(*Federation) void;
    pub fn cycle(*Federation) !CycleReport;                  // wall clock
    pub fn cycleAt(*Federation, sched_ms: u64) !CycleReport; // injectable schedule clock
    pub fn backoffMs(*Federation, failures: u32) u64;
    pub fn pruneAllowed(*const Federation) bool;
    pub fn compact(*Federation, Store.CompactOptions) !Store.CompactReport; // refuses prune when federated
    pub fn run(*Federation, stop: *std.atomic.Value(bool), max_cycles: usize) !void;
};
pub const PeerReport = struct { name, outcome, error_name, message(), push_wire, pull_wire,
                                pushed_new, pulled_new, duplicates, push_rejected, retryable,
                                push_held, consecutive_failures, next_due_ms; transfers() };
pub const CycleReport = struct { at_ms, peers: []PeerReport; transfers(); failures(); deinit(allocator) };
```

`store_lock` MUST be `&server.mutex`. The store is not thread-safe, and the
server already guards it with that mutex. A second lock over the same store is
the bug this exists to prevent.

---

## 2. Wiring (command layer — not done here)

1. Each server gets a `federation.json` with the SAME member list. Only `self`
   differs. Credentials are not in it: `credential` is a label for humans.
2. Each sibling is issued a credential with `hkm sync cred issue <id> --may-forward`
   on the server it will push to. A relay without that flag is refused (§4).
3. Each server builds a `Federation` with `&server.mutex`, and a `tokens` list
   holding, per sibling, the secret THAT sibling issued to this server. Resolve
   those from the environment in the command layer. Never write them to disk.
4. Run `Federation.run` beside `Server.run`, stopped by the same signal flag.
5. `compact --prune` must go through `Federation.compact`. Calling
   `Store.compact` directly on a federated server reintroduces §5.

---

## 3. Topology — recommendation and measurement

Measured in-process on loopback, 12 unique ops authored per server, every server
reconciled to convergence. "Needed" means each op delivered once to each of the
other N−1 servers. The ratio is ops on the wire ÷ needed.

| shape | N | ops on the wire | needed | ratio |
|---|---|---|---|---|
| star (1 primary, rest replicas) | 3 | 72 | 72 | **1.00** |
| dual primary (2 primaries, rest replicas) | 3 | 120 | 72 | 1.67 |
| full mesh | 3 | 120 | 72 | 1.67 |
| star | 5 | 240 | 240 | **1.00** |
| dual primary | 5 | 528–540 | 240 | 2.20–2.25 |
| full mesh | 5 | 816–828 | 240 | 3.40–3.45 |

The dual and mesh N=5 ranges are concurrency noise across repeated runs. The quiet pass (a full round
with nothing new) moved **0 ops** in every shape, and ten extra quiet passes
moved 0 in each. No loop or ping-pong survives a converged realm.

How the star got to 1.00. The first version of the mirror gave 1.50 (108 ops).
Two echoes caused it, and both are fixed:

- It pulled after pushing, so ops it had just sent came straight back on the
  pull. Now it pulls first, then steps the pulled cursor over its own accepted
  ops when the sibling's tail moved by exactly the accepted count. (1.50 → 1.33)
- It pushed a sibling's own ops back to it. Now the push filters
  `exclude_device` = the sibling's id. An op authored by the sibling is already
  on the sibling. Ops relayed from a third server are still pushed. (1.33 → 1.00)

I did not measure the mesh before those fixes, so I cannot say how much of the
mesh figure they removed.

**Recommendation: hub-and-spoke with one primary, for up to about five regions.**
It is the only shape that moves each op exactly once per server. The cost is
availability, and it is stated plainly: while the primary is down, the replicas
do not reconcile with each other. Devices still write to their nearest server
and sync with it, so no device is blocked. Cross-region convergence resumes
automatically through the backoff when the primary returns.

Use a dual primary when a single primary is unacceptable. It is a failover
choice, not an efficiency choice: at N=3 it is exactly a mesh. Use a full mesh
only for three or four servers where availability outweighs the N−1 cost.

---

## 4. What `may_forward` gates, and what it does not

Source: `server.zig` `forwardRefused` (called from `onPush`), `creds.zig`
`Entry.grantsRealmAuthority`, `server.zig` `refusalFor`.

**Gates:** only PUSH. A push is refused as a whole batch, with `not_your_op`,
when any op's device differs from the device the credential said hello with.
Without the flag, a credential may push only its own device's ops. A federated
relay must push other devices' ops, so every sibling credential needs it. A
refused batch sends nothing; the report shows `PeerRefused` and the server's
message. Tested: `a relay without may_forward is refused by the peer`.

**Does not permit:**

- Realm authority. A credential never grants `consume`, `commit`, or the
  membership bypass. Only the realm token does.
- Scope escape. The credential's scope still applies to every read and write.
- Writes when read-only. `read_only` still refuses every push, `may_forward` or not.
- Lapsed credentials. Expiry is enforced on every operation.
- Authorship checks. The server does not verify who signed an op, because ops
  are not signed. A relay can attribute any op to any device.
- Dev-seq protection. A relay can consume another device's `(device, dev_seq)`
  ids, so that device's real writes are later dropped as duplicates. Nothing in
  the engine prevents this today.

The consequence for federation: an op is as trustworthy as the least
trustworthy server it passed through. Issue `may_forward` only to servers you
would trust with the realm's whole history.

---

## 5. Compaction hazard — precise statement

Engine behaviour, in `store.zig`:

- `Store.compact(prune=true)` removes ops that are superseded and sit at or below
  the prune horizon, then renumbers the survivors densely from 1.
- After the swap it re-bases cursors by **clamping only**:
  `for devices: if (acked > end) acked = end`. It never maps an old sequence to
  its new position.
- Two kinds of cursor live in the old numbering and are not re-based:
  1. this server's device acknowledgements (`devices.json`), which vote on the horizon;
  2. every sibling's pull cursor **for this server**, held in the sibling's
     `peers.json` (the sibling's `pulled` is a position in THIS server's log).

Consequence. A cursor c that sits above P pruned ops now refers to the op that
was at c+P. The sibling asks `since=c`, receives only ops after c+P, and reports
`pulled=0`, "in sync". Ops in (c, c+P] are never delivered. The sibling's
acknowledgement then lets this server's horizon advance past ops that sibling
never saw. The divergence is silent and permanent until that cursor is reset.

Demonstrated: `compaction on a federated server strands a sibling, and the guard
refuses the prune`. A holds `f=1, f=2, g, h`. B syncs to seq 4. A prunes (drops
the superseded `f=1`) and writes `k`, which lands at seq 4. B syncs and reports
`pulled=0`. A holds `{f:2,g:1,h:1,k:1}`. B holds `{f:2,g:1,h:1}`.

**Guard (in this file):** `Federation.pruneAllowed` is false whenever any linked
sibling exists, and `Federation.compact` refuses `prune` in that case. A
non-pruning compaction renumbers nothing and stays allowed. The guard only
protects callers that go through `Federation.compact`.

**Cost:** a federated realm cannot prune, so its log grows without bound on
every server until the engine is fixed. That is safe but it is not a steady
state.

**Fix, in the engine (not made here).** Either:

1. Keep sequence numbers stable across compaction, leaving gaps where ops were
   pruned. Cursors then need no re-base. `collectSince` starts from `firstAfter`,
   which looks like a search by sequence, but I did not check that the log's
   index tolerates gaps. This is the likely smallest correct change, and it is
   unverified.
2. Put a log epoch in `welcome`, bump it on every prune, and make a sibling reset
   `pulled` to 0 on an epoch change. Replay is idempotent, so this is correct,
   and it costs one full re-pull per prune.

Either fix also needs device acks re-based or the epoch to invalidate them.

---

## 6. Relayed devices pin the prune horizon at zero (finding)

`store.zig` `applyRemote` calls `deviceSlot(o.device)` for every op it accepts.
That registers each op's AUTHOR as a sync participant with `acked = 0`.
`pruneHorizon` takes the minimum over non-forgotten records. A phone that only
ever talks to server A, and whose ops reach server B by relay, is therefore
registered on B. It never connects to B, so B's horizon is 0 until someone runs
`hkm sync forget`.

Demonstrated: `a device relayed through a server pins that server's prune
horizon at zero`. Consequence: relay servers never compact. That is safe, with
the same unbounded growth as §5.

Proposed fix: only a device that has said `hello` to this server (a connection
identity) should hold its horizon. Relayed-only authors should not.

Do not automate `forget` for relayed devices. Nothing marks a record as
relayed-only, so the cleanup cannot tell a real device from a relayed one.

---

## 7. Changes I need in files I do not own

1. **`src/sync/root.zig` — register `edge.zig`.** Add
   `pub const edge = @import("edge.zig");` and `_ = edge;` to the test block.
   Without this, the 13 edge tests do not run from `root.zig` or from
   `src/tests.zig`, and nothing in the build says so. `ci/check-test-manifest.sh`
   passes anyway. It assumes `root.zig` references every file beside it, which is
   false for this file. That is a false negative in the checker.

2. **`src/sync/store.zig` — compaction re-base** (§5). Fix option 1 or 2. Until
   then, federated servers must not prune. Enforce it in the command layer.

3. **`src/sync/store.zig` — relayed authors hold the horizon** (§6).

4. **`src/sync/client.zig` — `SyncReport` has no wire counts.** `syncOnce`
   cannot say how many ops it moved in each direction, so `edge.zig` mirrors its
   cursor rules rather than calling it. Proposed fields: `push_wire`,
   `pull_wire`, `pull_duplicates`. With them, edge can delete its mirror. Until
   then, a change to `syncOnce`'s cursor logic must be made in both places.

5. **`src/sync/client.zig` — `syncOnce` push does not hold a retryable refusal.**
   `syncOnce` advances `pushed` past a batch whatever the reply says. The server's
   push reply has no per-op retryable flag, so a push rejected for
   `ClockDriftTooLarge` or `LogFull` is not re-offered by the sender. I believe
   the reverse pull recovers it in a symmetric federation, because the receiver
   pulls the same op from the sender's log and holds that cursor. I have not
   tested that claim. The edge mirror holds the whole batch when the first error
   is retryable. That is conservative, and it only checks the first error.

6. **`src/sync/server.zig` — `welcome` should carry an epoch** (§5, fix 2), and
   the server should serve `renderHint` so devices can rank siblings.

7. **`src/sync/client.zig` — no read deadline.** A sibling that accepts TCP and
   then goes silent holds its task forever. `Federation.cycleAt` awaits every task
   before it returns, so that holds the cycle, not just the sibling. The store
   lock is not held during I/O, so the other servers and devices are not
   affected. This federation loop does stall. See §8.

8. **`src/commands/sync.zig`** — the command layer changes in §2, step 5 and §2
   steps 1–4. Not mine to make.

---

## 8. Known gaps in this implementation

- **A silent sibling stalls the federation loop.** Refused or fast-failing
  siblings are isolated and tested. A sibling that accepts a connection and never
  answers is not. There is no read timeout in `client.zig`, and `cycleAt` awaits
  all launched tasks. Fix: a read deadline in `client.zig` (§7, item 7), or
  moving to a detached loop that applies results as they arrive.
- **Topology drift is not detected.** If two servers hold different
  `federation.json` files, edge direction can double-dial or miss an edge. A
  later version should compare a hash of the member list in `hello`.
- **The `dials` rule assumes one shared list.** Each server computes its own
  direction from that list. Nothing checks that the lists agree.
- **Peer cursors are keyed by member name.** Renaming a sibling resets its
  cursor, which costs a full re-pull. That is safe, but it is not free.

---

## 9. Storage cost of federation

Every server holds the full realm. Federation does not shard, so storage is
N × a single replica.

Your measurement: a 500k-op log is about 47 MB on disk and about 93 MiB resident.
I did not re-measure. Applied to a federation:

| regions | disk, whole realm | resident, whole realm |
|---|---|---|
| 1 | 47 MB | 93 MiB |
| 3 | 141 MB | 279 MiB |
| 5 | 235 MB | 465 MiB |

Because a federated server may not prune (§5), these are growth figures, not
steady-state figures. Every region's log grows with every op ever written.

---

## 10. Nearest-peer hint

`rankForRegion` orders siblings: same region first, then list order, and empty
endpoints are skipped. `nearest` probes the top few candidates with a real
connect, anonymous hello and ping, and keeps the fastest that answers.

A wrong hint costs a probe, never correctness. Every server converges with every
linked server, so whichever one a device picks, the answer is the same. Tested:
`a nearest-peer hint orders by region, and a wrong hint costs a probe, not
correctness`. The hint's dead endpoint is probed, fails, and the live one is
chosen. The published hint never includes a credential label.

Not done: the server does not serve `renderHint` yet (§7, item 6), and a device
needs a credential for each server it probes. Probe RTT is measured on loopback
only, so the probe is shown to choose correctly, not to choose the nearest.

---

## 11. Test evidence

`zig test src/sync/edge.zig`, final run:

```text
headline: 3 servers + 2 devices converged in 3 passes: {"name":"from-B","visits":2}
amplification star  N=3: unique ops=36, deliveries needed=72, ops on the wire=72, accepted=72, ratio=1.00, quiet-pass transfers=0
amplification dual  N=3: unique ops=36, deliveries needed=72, ops on the wire=120, accepted=72, ratio=1.67, quiet-pass transfers=0
amplification mesh  N=3: unique ops=36, deliveries needed=72, ops on the wire=120, accepted=72, ratio=1.67, quiet-pass transfers=0
amplification star  N=5: unique ops=60, deliveries needed=240, ops on the wire=240, accepted=240, ratio=1.00, quiet-pass transfers=0
amplification dual  N=5: unique ops=60, deliveries needed=240, ops on the wire=540, accepted=240, ratio=2.25, quiet-pass transfers=0
amplification mesh  N=5: unique ops=60, deliveries needed=240, ops on the wire=828, accepted=240, ratio=3.45, quiet-pass transfers=0
HAZARD DEMONSTRATED: A has {"f":2,"g":1,"h":1,"k":1}; sibling B holds {"f":2,"g":1,"h":1} and reports pulled=0
RELAY PIN DEMONSTRATED: s2 holds the relayed op, pruneHorizon()=0
All 205 tests passed.
```

The 205 includes the engine's own tests, which `server.zig` pulls in when it is
imported. The 13 edge tests are the ones listed by name in the run. Stability:
four further runs gave the same ratios, with mesh N=5 between 3.40 and 3.45.

---

## 12. What I did not verify

- No real WAN, no real latency, no real partition. Every server is a loopback
  listener in the same process. "Down" means a stopped listener (connection
  refused). A silent or blackholed peer was not tested, and §8 says it stalls.
- Convergence and amplification are shown on loopback, with 12 ops per server.
  The ratios do not depend on latency. Timing and throughput were not measured.
- TLS endpoints, unix-socket endpoints and `https://` probing were not exercised.
- The `run` loop and the wall-clock `cycle()` path were not run. Tests use
  `cycleAt`. The fallback that runs a job inline when `Group.concurrent` fails was
  not exercised.
- The push-side retryable hold (§7, item 5) has no test. Its first-error-only
  behaviour is unverified.
- Encrypted realms, `require_membership`, token expiry during a federation run,
  and mid-run revocation of a relay's `may_forward` were not tested together with
  federation.
- Crash durability was not tested. I did not test power loss or a torn cursor
  file. The fsync and rename behaviour of the cursor files was read, not
  exercised.
- The storage figures in §9 are your measurement, not re-measured here.
- The 15-defect review was not re-run against this file. The contract checker
  (`.claude/agents/contract-checker.md`) was not run.
- Nothing was committed, pushed, tagged or released.
