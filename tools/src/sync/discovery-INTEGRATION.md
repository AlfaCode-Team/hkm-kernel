# discovery.zig — integration notes

Peer-to-peer discovery over mDNS/DNS-SD (RFC 6762 / 6763). The module is
self-contained: it imports `ids.zig` and `std` and nothing else, so it tests
standalone with `zig test src/sync/discovery.zig`. It is deliberately NOT yet
wired into `root.zig`, so the engine suite is unchanged at 187/187.

Status: **19 own tests passing**, one of which is a real socket on a real
multicast group — see §5.

---

## 1. What it does, and what it deliberately does not

It answers one question: *which devices on this LAN serve this realm, and on
what address and port?* It replaces the step where a user types an endpoint.

It does **not** transport ops. A discovered `Known` yields an endpoint string
(`host:port`) that goes straight into the existing `client.Endpoint` /
`syncOnce` path, so peer-to-peer sync is the current client talking to the
current server — the engine already had the symmetric halves, it only lacked
the address book. That is why this is a new file and not a protocol change.

It does **not** authenticate. Multicast is unauthenticated by construction:
anyone on the segment can announce anything, including a realm id they do not
serve. The realm id in a TXT record is a FILTER, not a credential. The
handshake that follows still has to do the work — `RealmMismatch` and token
checking in `proto.zig` are what make a wrong or hostile peer harmless. Do not
present discovery as a security boundary anywhere in the docs.

## 2. The export line for `root.zig`

Add beside the other modules:

```zig
pub const discovery = @import("discovery.zig");
```

and in the `test { … }` block at the foot of the file, so lazy analysis picks
the tests up (a module not referenced from a test block contributes no tests):

```zig
    _ = discovery;
```

Names a command types, beside the other aliases:

```zig
pub const Peer = discovery.Peer;
pub const PeerTable = discovery.Table;
pub const Responder = discovery.Responder;
```

`Responder` collides with nothing today; `Peer` does **not** collide with
`blob.FloorPeer`, which is a different concept (a device holding a blob) and
keeps its own name.

## 3. The CLI verbs

Three, in `src/commands/sync.zig`:

- **`hkm sync serve --announce`** — after the server binds, open a `Responder`
  and announce once, then re-announce on a timer at `default_ttl_s / 2`
  (60 s). DNS-SD consumers treat a record as gone at TTL expiry, so an
  announcement cadence longer than half the TTL makes the service blink. On
  `OpenError` (no multicast on this box, port held with no `SO_REUSEPORT`),
  log a warning and keep serving — discovery is an optional half, never a
  reason to refuse to serve.

- **`hkm sync peers [--realm <id>] [--for <seconds>]`** — open a `Responder`,
  send one query with `want_unicast = true` (the top bit of the class word
  asks for a unicast reply, which keeps the first response off the group and
  is what a short-lived CLI wants), then `poll` into a `Table` until the
  deadline. Print `instanceName`, `endpoint`, realm and age. Default window
  2 s; a cold network needs 3 for Bonjour's own retransmit schedule.

- **`hkm sync now --discover`** — the point of the exercise. Discover, filter
  to this store's realm id, and sync to each dialable peer in turn, reporting
  per peer. A failure against one peer must not abort the rest: a laptop that
  has gone to sleep since it announced is the normal case, not an error.

`--announce` and `--discover` are opt-in flags, not defaults. A tool that
multicasts without being asked is a surprise on a corporate network.

## 4. Call shape

```zig
var r = try discovery.Responder.open(io, discovery.mdns_port);
defer r.close();

try r.announce(allocator, .{
    .instance = instance_name,        // ≤ 63 bytes, one DNS label
    .host     = host_name,            // "<something>.local"
    .port     = listen_port,
    .realm    = store.realmId(),
    .device   = store.deviceId(),
    .proto    = 1,
    .ipv4     = local_v4,             // optional; omit and peers resolve the name
});

var table = discovery.Table.init(store.realmId(), store.deviceId());
var buf: [discovery.max_message]u8 = undefined;
while (deadline_not_reached) {
    if (try r.poll(arena, &buf)) |peer| _ = table.observe(peer, nowMs());
}
_ = table.expire(nowMs());
for (table.list()) |known| {
    var eb: [128]u8 = undefined;
    const ep = try known.endpoint(&eb);   // prefers the literal address
    // → client.Endpoint.parse(ep) → syncOnce
}
```

`poll` takes an **arena**: a parsed `Peer` borrows names out of the message
buffer, and `Table.observe` copies what it keeps into fixed-size fields. Reset
the arena per poll or per window, not per peer.

`Table` is realm-filtered, excludes `self_device`, expires on TTL, and is
bounded at `max_peers = 64`. `observe` returns `true` when the peer was new or
changed, which is the signal to re-dial; a repeat announcement of an unchanged
peer returns `false` so a caller can idle.

## 5. What was verified, and how

Codec, peer table and TTL expiry are covered by 18 tests with no socket in
them, including a round trip that builds an advert and parses it back.

The nineteenth test, *"a responder binds beside the system responder,
announces, and hears itself"*, opens a real socket, joins 224.0.0.251, sends a
real announcement and parses it back off the group. It runs green on this
machine (aarch64 macOS 27.2, with mDNSResponder already holding 5353). It
returns `error.SkipZigTest` when multicast is unavailable, so a container with
no interface up does not fail the suite — which means a green run elsewhere is
not by itself proof the wire path works there; look for `SKIP` in the output.

That test is why two defects exist as fixes rather than as bugs:

- **A plain bind of 5353 fails with `AddressInUse`** on any machine running
  Bonjour or Avahi — which is most of them. The descriptor is therefore
  created by hand (`extern "c" fn socket`, since `std.posix.socket` and
  `std.posix.bind` no longer exist in Zig 0.17.1) so `SO_REUSEADDR` and
  `SO_REUSEPORT` can be set before `bind`.
- **`IP_ADD_MEMBERSHIP` panicked rather than erroring.** The `in_addr` was
  built with `std.mem.readInt(u32, &a, .big)`, which reverses the bytes on a
  little-endian host, so the kernel saw 251.0.0.224 — not a multicast address
  — and returned EINVAL, which `std.posix.setsockopt` treats as `unreachable`.
  `s_addr` is network byte order, i.e. the bytes in written order, so it is
  `@bitCast`, never `readInt`. Every codec test passed straight over this.

## 6. What was NOT verified

- **Two machines.** Everything above is one host talking to itself over the
  group. Loopback multicast exercises the codec, the socket options and the
  group join, but not a second NIC, not a switch that prunes multicast, and
  not the IGMP snooping that silently drops it on a managed network.
- **IPv6.** `mdns_group_v6` is declared and unused. `Responder` is v4 only.
- **Windows.** Untested, and `extern "c" fn socket` is a Winsock symbol with
  different semantics for `SO_REUSEADDR` (it permits hijacking, not sharing).
  Treat Windows as unsupported until somebody runs it; `OpenError` will at
  least make it a refusal rather than a wrong answer.
- **Conflict handling.** RFC 6762 §9 requires probing for a name already in
  use and renaming. We do not probe. Two devices with the same instance name
  on one segment will both answer, and a consumer will see them alternate.
  The device id in TXT distinguishes them for `Table`, but Bonjour browsers
  (`dns-sd -B`) will show one flapping entry.
- **Interaction with the OS responder beyond coexistence.** We bind beside
  mDNSResponder; we do not register through it. On macOS the supported path is
  `DNSServiceRegister`, and a future version that wants to appear in
  `dns-sd -B` reliably should use it rather than this socket.
- **Rate limiting.** RFC 6762 §6 caps response rate. We send what we are told
  to send. The CLI cadence in §3 is within the spirit of it; a library caller
  in a loop is not.
