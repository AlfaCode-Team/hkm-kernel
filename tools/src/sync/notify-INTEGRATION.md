# notify.zig — what it needs from files it does not own

`src/sync/notify.zig` is complete and self-tested (25 tests, including one that
delivers a signed webhook over loopback and verifies the signature at the
receiver). Nothing below changes its behaviour; each item wires it in.

## 1. `src/sync/root.zig` — export and test

```zig
// before
pub const creds = @import("creds.zig");
// after
pub const creds = @import("creds.zig");
pub const notify = @import("notify.zig");
```

```zig
// before
    _ = creds;
// after
    _ = creds;
    _ = notify;
```

Reason: Zig analyses a file only when something references it, so a module that
is not in that test block contributes no tests at all. `tools/ci/check-test-manifest.sh`
enforces the same rule for `src/tests.zig`.

## 2. `src/sync/server.zig` — the hook point

The notifier needs to see ops as they land, and must not run on the write path.
Two edits:

```zig
// before — Server's fields
    creds: creds_mod.Set,
// after
    creds: creds_mod.Set,
    push: ?*notify.Registry = null,
    coalescer: notify.Coalescer = undefined,
```

and, wherever `push` ops are committed to the store (the handler that answers
`{"t":"push"}`), after the append succeeds and **outside** any lock the write
path holds:

```zig
for (accepted_ops) |o| {
    if (self.push) |reg| {
        for (reg.entries.items, 0..) |*t, ti| {
            const ev_probe: notify.Event = .{
                .realm = self.store.realmId(), .scope = o.partition,
                .cursor_from = o.log, .cursor_to = o.log, .ops = 1,
                .kinds = (notify.KindSet{}).with(o.kind), .writer = o.device,
            };
            if (!t.wants(ev_probe)) continue;
            self.coalescer.note(ti, notify.nowMsOf(self), o.partition,
                o.collection, o.doc, o.kind, o.device, o.log);
        }
    }
}
```

Delivery belongs in the same place the server already does periodic work (the
accept loop's idle branch): call `coalescer.drain`, then `notify.send` per
event, then `coalescer.release`. **`release` must come after the sends**, not
before — the events borrow the pending slots' buffers, so releasing first hands
`send` a scope string that has already been overwritten. The test
`"a window still open is not drained, and a closed one is released once"`
pins that ordering.

Do NOT call `send` while holding the realm's advisory lock. A relay that
accepts a connection and then stops answering would otherwise block every
writer for the length of its own timeout.

## 3. `src/commands/sync.zig` — operator verbs

```
hkm sync push add <id> --url U --secret S [--scope S] [--device D] [--debounce MS]
hkm sync push ls                     every target, its counters and last status
hkm sync push disable <id>           stop delivering, keep the history
hkm sync push test <id>              send one synthetic event, print the status
```

`push test` matters more than it looks: every failure mode here (wrong path,
clock skew past the replay window, a secret that does not match) returns a
plain HTTP status, and an operator needs to see it without waiting for a real
write. Add `--secret-file` too — a secret on the command line lands in shell
history.

Remember `util.unknownFlag(args, known)`: every other verb in this file refuses
a mistyped flag rather than ignoring it, and a `--dry-run` that silently became
a real delivery would be the same class of bug `hkm module delete --dryrun` was.

## 4. `src/sync/server.zig` — `welcome`'s feature list

Add `"push"` to `features` when `--push` is in force, next to `membership`.
A client cannot otherwise tell whether a realm will wake it.

## 5. Docs — `docs/hkm-sync.md`

The Limits section currently has no push entry. Suggested, in that section's
voice:

> - **Push is a signed webhook, not a push gateway.** APNs accepts only HTTP/2
>   and FCM's HTTP v1 token is RS256; this runtime has neither an HTTP/2 client
>   nor an RSA signer, so the engine delivers an HMAC-signed webhook to a relay
>   the operator runs, and `notify.providers` builds the APNs and FCM bodies so
>   the relay invents no field names. A notification carries the scope, the
>   collection, the document, the cursor range and the op kinds — and **no
>   values**, because it travels over infrastructure the operator does not
>   control and, for APNs and FCM, is readable by Apple and Google.

Also worth a line in `## The protocol`: push targets live in `<realm>/push.json`
and are never in the oplog, for the same reason `creds.json` is not.

## 6. Not built, deliberately

- **No APNs or FCM delivery from the engine.** Verified by execution, not
  assumption: `std.crypto.auth.hmac.sha2.HmacSha256` and
  `std.crypto.sign.ecdsa.EcdsaP256Sha256` are present in 0.17.1;
  `std.crypto.sign.rsa` is **absent**, so an FCM service-account JWT cannot be
  minted here at all. APNs needs HTTP/2, which would mean HPACK, stream
  multiplexing and flow control inside a sync engine to deliver 200 bytes.
- **No retry scheduler.** `backoffMs` and `classify` give the schedule and the
  verdict; the loop that owns a timer belongs in server.zig, which I do not own.
- **No per-device push token registry.** A target is a relay, and the relay maps
  devices to tokens — that is its job, and it already needs a device table to
  talk to APNs and FCM.

## 7. What I did not verify

- Delivery over **TLS**. The loopback test is cleartext `http://127.0.0.1`.
  `send` takes the TLS path from `tls.Session.start` exactly as `client.zig`
  does, but no test exercises `https://` against a real certificate.
- A **unix-socket** relay. The code path is the same `net.UnixAddress.connect`
  the client uses; it is untested here.
- Behaviour against a **real** APNs or FCM endpoint. The payload tests assert
  the JSON parses and carries the right fields; neither Apple nor Google has
  seen one.
