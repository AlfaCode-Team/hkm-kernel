# hkmsync managed-cloud control plane: integration notes

`src/sync/cloud.zig` owns many realms on one host, provisions them, and exposes
an operator API. It is self-contained: `zig test src/sync/cloud.zig` runs its
tests, and the engine's own suites it imports, with no edits to any other file.

Nothing outside `cloud.zig` and this file was changed. The items the wiring
needs are under "Changes I need in files I do not own" below.

## Public API

```zig
pub fn residentBytes(disk_bytes: u64) u64
pub const State = enum { active, suspended, archived };
pub const Quota = struct { max_log_bytes: u64, max_devices: u32 };
pub const Realm = struct { id: u64, name, dir, owner: []const u8, created_ms: u64, state: State, quota: Quota, port: u16, purge_at_ms: u64 };
pub const Usage = struct { id, state, listener: []const u8, ops, bytes, resident_bytes, resident_ceiling, devices, last_activity_ms, connections, credentials_live };
pub const CredView = struct { id, label, scope: []const u8, device: ?DeviceId, read_only, may_forward, revoked: bool, created_ms, last_seen_ms, expires_ms: u64 };
pub const Options = struct { operator_token: []const u8, resident_ceiling: u64, default_quota: Quota, delete_retention_ms: u64, sync: log_mod.SyncMode, log: ?server_mod.LogFn };

Host.open(allocator, io, root, options) !*Host
Host.close(self) void
Host.createRealm(self, CreateOptions{name, owner, quota: ?Quota}) !u64
Host.suspendRealm / resumeRealm / archive (self, id) !void
Host.markDelete(self, id) !u64          // step one; returns purge_at_ms
Host.purge(self, id) !void              // step two; refused before the retention window
Host.usage(self, id) !Usage             // loads the realm if needed
Host.view(self, arena, id) !Realm
Host.listViews(self, arena) ![]Realm
Host.issueCredential(self, id, IssueOptions{id, label, scope, device, read_only, may_forward, expires_ms}) ![]u8   // secret, once
Host.credentials(self, arena, id) ![]CredView
Host.revokeCredential(self, id, cred_id) !bool
Host.documentJson(self, id, partition, collection, doc) !?[]u8
Host.promote(self, id) !void            // called by refusers; loads an evicted active realm
Host.isLoaded(self, id) bool

Api.init(host, allocator, io) Api
Api.bind(self, "127.0.0.1:PORT") !u16  // loopback only
Api.serve(self) void                    // run with group.concurrent
Api.shutdown(self) void
```

`Host.clock_ms` is a test hook: when set, the control plane reads that clock
instead of the wall clock, so the retention window can be crossed in a test.

## Operator API

Loopback HTTP/1.1, one request per connection. Every route except
`GET /v1/healthz` needs `Authorization: Bearer <operator token>`.

| Route | Effect |
|---|---|
| `GET /v1/healthz` | liveness, no token |
| `GET /v1/realms` | list |
| `POST /v1/realms` | provision `{name, owner, quota:{max_log_bytes, max_devices}}`, 201 |
| `GET /v1/realms/{id}` | realm row and live usage |
| `GET /v1/realms/{id}/usage` | usage only |
| `POST /v1/realms/{id}/suspend \| resume \| archive` | state change |
| `POST /v1/realms/{id}/delete` | step one of delete: mark, archive, start retention |
| `POST /v1/realms/{id}/purge` | step two: remove after retention |
| `GET /v1/realms/{id}/credentials` | list; never a secret or hash |
| `POST /v1/realms/{id}/credentials` | issue `{id, label, scope, device, read_only, may_forward, expires_in_ms}`, 201, secret returned once |
| `POST /v1/realms/{id}/credentials/{cid}/revoke` | revoke |

Status codes: 400 bad request, 401 missing or wrong operator token, 404 no such
realm or credential, 409 invalid transition, a live connection, retention not
elapsed, or device quota, 503 host at its resident ceiling, 507 realm too large
for the ceiling.

## The sync port and its named refusals

Each realm has one loopback port, recorded in the registry on first open and
kept for life. While the realm is served, the port belongs to its `Server`.
Otherwise a refuser holds it and answers the first line with a named reason:

| Code | When |
|---|---|
| `realm_suspended` | state suspended |
| `realm_archived` | state archived, including a marked-for-delete realm |
| `realm_loading` | active, but evicted; loading now. Retry in a moment |
| `host_full` | active, evicted, and no room under the ceiling |
| `realm_too_large` | active, and its oplog alone exceeds the ceiling |
| `realm_unavailable` | active, evicted, and the load failed for another reason |

The engine's own `unauthorised`, `credential_expired` and `realm_mismatch`
come from `Server` as before. A refusal is written as one protocol error line,
or as an HTTP 503 with the same JSON when the first bytes are `GET ` or `POST `.

## Lifecycle

```
active ──suspend──▶ suspended ──resume──▶ active
  │                    │
  └────archive─────────┴──▶ archived ──delete (mark)──▶ archived, purge_at set
                                                          │
                                       purge after delete_retention_ms (default 7 d)
                                                          ▼
                                                  directory and row removed
```

`suspend` and `archive` are refused with 409 while a sync connection is live on
the realm, and so is a delete mark that has to archive such a realm. Retry once it
has closed. A marked realm stays
readable through `documentJson` and `usage`; nothing is removed until `purge`.

## Resident memory: the arithmetic

The engine reads a realm's whole oplog into memory at open (`Log.bytes`) and
indexes it (`Log.entries`, `Log.index`, `Store.doc_index`). The brief's
measurement is 2.1x the file size resident (a 500k-op, ~47 MB log is ~93 MiB
resident). `resident_permille = 2100` encodes that factor.

- An open realm costs `2.1 * oplog bytes` resident.
- The host's ceiling is the sum of that over open realms.
- Default ceiling 1 GiB: holds 1 GiB / 2.1 ~= 488 MiB of oplog across every realm open at once.
- One realm at the default 64 MiB quota costs 64 MiB * 2.1 ~= 134 MiB resident.
- One 512 MiB realm costs 512 MiB * 2.1 ~= 1.05 GiB, so it needs a ceiling above that to open at all.

Admission (`admit`) evicts the least-recently-used open realm that has no live
connection, until the new realm fits. A realm with a connection is never
evicted. If nothing can be evicted, the caller gets `HostFull`. A realm whose
own estimate exceeds the ceiling gets `RealmTooLarge` and is not opened.

Accounting uses the file size at the moment of admission. A realm that grows
while open is re-counted at the next admission, not at the moment it grows.

## On-disk shape

```
<root>/
  registry.json        the realm table, owned by the control plane
  host.key             64 hex chars, mode 0600: derives each realm's internal sync token
  lock                 exclusive advisory lock: one control plane per root
  realms/<slug>/       one ordinary realm directory (realm.json, oplog.hkml, devices.json,
                       peers.json, consumers.json, creds.json, lock)
```

`registry.json`, as written by `saveRegistry`:

```json
{"format": 1, "realms": [
  {"id": "9f3a0c1b2d4e5f60", "name": "clinic", "dir": "realms/0a1b2c3d4e5f6071",
   "owner": "ops", "created_ms": 1765584000000, "state": "active",
   "quota": {"max_log_bytes": 67108864, "max_devices": 1000},
   "port": 41237, "purge_at_ms": 0}
]}
```

Written atomically through `store.writeFileAtomicIn`. `host.key` is written
through a local owner-only writer so the file is never readable by another
account, not even briefly.

## Security properties

- **Operator and sync tokens are disjoint.** The operator token lives only as a SHA-256 digest in memory. Each realm's sync token is `HMAC-SHA256(host.key, "realm-sync|" + realm id)`, never returned by any call, and never equal to the operator token. A realm with no device credential accepts nothing.
- **No open realm.** The realm's `Server` is always given a non-empty token, so the engine's "no token, no credentials means realm authority" default cannot apply to a cloud-served realm.
- **Loopback only.** The operator listener refuses any non-loopback bind. Sync ports are loopback too.

## Changes I need in files I do not own

1. **`server.zig`: revocation and expiry on live sessions.** Revocation is checked at `hello` only, so a revoked device keeps its open session until it disconnects. The brief asks for a revoked credential to be refused, and the test proves refusal on the next connection. Cutting a live session needs `creds.verify` on each operation, the way expiry already works.
2. **`server.zig`: fail-closed realm token.** `Conn.onHello` grants realm authority when `options.token` is empty, no partition tokens exist and no credentials exist. Any caller embedding `Server` directly gets an open realm. `cloud.zig` avoids this by always deriving a token. The default is still unsafe.
3. **`server.zig`: an activity hook for the LRU.** Recency is refreshed only by operator calls and by loads. A realm served only by sync traffic is not refreshed while connected-and-idle between connections, so it can be evicted while busy. An `on_activity` callback in `Options` would close this.
4. **`store.zig` / `server.zig`: a per-store device cap.** `Store` registers devices up to the global `max_devices` of 10,000. `cloud.zig` enforces the realm's `max_devices` only at credential issue, not against devices that register anonymously at `hello`.
5. **`server.zig`: serve a pre-accepted stream.** A public `Server.serveStream(stream, first_line)` would let one port route by realm id from the hello, so the endpoint stays stable across eviction. The current design, one port per realm recorded in the registry, works without it.
6. **`root.zig`: re-export.** Add `pub const cloud = @import("cloud.zig");` and `_ = cloud;` to its test block, so `zig build test` covers it.
7. **`commands/sync.zig`: CLI wiring.** `hkm sync cloud serve --root DIR --listen 127.0.0.1:PORT --operator-token-file FILE`, reading the token from a 0600 file rather than a flag, and realm and credential verbs over the API. Not written.

## Deployment shape

Run `Host.open` and `Api.serve` in one process per root. Put a TLS terminator in front of the operator listener if operators reach it over a network. A front proxy maps a hostname to a realm's sync port, which is in the registry and in `GET /v1/realms/{id}`. In-process hostname routing is not built.

## What I did not verify

See the final report. In short: the suite is single-client and sequential; load, many simultaneous realms, crash recovery and TLS are not exercised here; the 2.1x factor is the brief's measurement and was not re-measured in this build.
