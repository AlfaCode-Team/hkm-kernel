# hkmsync C ABI: integration

`src/sync/capi.zig` and `include/hkmsync.h` are the whole C ABI. Neither file
is wired into the build yet, because `root.zig` and `build.zig` are outside
their owner's change set. The two snippets below are what makes them live. Both
were applied to a scratch copy of `src/sync` and built there, not in the repo.

## 1. `src/sync/root.zig`: export the module and run its tests

Before:

```zig
pub const client = @import("client.zig");
```

After:

```zig
pub const client = @import("client.zig");
pub const capi = @import("capi.zig");
```

and in the `test { … }` block, after `_ = client;`:

```zig
    _ = client;
    _ = capi;
}
```

Why both lines:

- The export line makes `capi` part of the engine's public surface. Other code
  can reach the same functions as Zig callers, the same way it reaches `client`.
- The test line is the one that matters. Zig analyses a file only when
  something references it, so `zig test src/sync/root.zig` never runs the 18
  C-ABI tests without it. That is the trap the comment in `root.zig` describes.

`capi.zig` imports `root.zig` and `root.zig` imports `capi.zig`. That cycle is
legal Zig: it compiles and the suite passes with both lines applied.

Verified: the scratch copy with both lines runs `zig test src/sync/root.zig -lc`
to **205 of 205 passed** (187 engine, 18 C-ABI). Unmodified `root.zig` on the
same tree: 187 of 187.

## 2. `tools/build.zig`: the static and shared library targets

Add this block at the end of `build()`, before its closing brace. It follows
the file's own style: `b.createModule`, then the artifact, then a named step.

```zig
    // ── the C ABI (src/sync/capi.zig) ───────────────────────────────────────
    const hkmsync_static = b.addLibrary(.{
        .name = "hkmsync",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sync/capi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const hkmsync_shared = b.addLibrary(.{
        .name = "hkmsync",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sync/capi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const hkmsync_step = b.step("hkmsync", "Build the hkmsync C library (static and shared) and its header");
    hkmsync_step.dependOn(&b.addInstallArtifact(hkmsync_static, .{}).step);
    hkmsync_step.dependOn(&b.addInstallArtifact(hkmsync_shared, .{}).step);
    hkmsync_step.dependOn(&b.addInstallHeaderFile(b.path("include/hkmsync.h"), "hkmsync.h").step);
```

Why a named step and not `b.installArtifact`:

- `installArtifact` hangs the library off the default install step. Every plain
  `zig build` and every `bundle.sh` run would then compile the whole engine a
  second time, for a consumer that is not building bindings.
- `zig build hkmsync` installs `zig-out/lib/libhkmsync.a`,
  `zig-out/lib/libhkmsync.dylib` (`.so` on Linux) and
  `zig-out/include/hkmsync.h`, and nothing else.
- `link_libc = true` is required. The library calls `malloc` and `free` through
  `std.c`, which is the allocator `hkmsync_free` releases with.

Verified: the block above, in a scratch `build.zig` over symlinks to the real
`src/` and `include/`, ran `zig build hkmsync` and produced the static
library, the shared library and the installed header. The step has not been run
from inside the real `tools/build.zig`.

Note for `zig build test`: the C-ABI tests read `include/hkmsync.h` and
`src/sync/capi.zig` by a path relative to the working directory. They pass when
run from `tools/`. A run from elsewhere fails with `FileNotFound` at the header
read, which is loud. It does not pass by checking nothing. The `zig build test`
invocation itself is not verified.

## 3. Engine observations (no change made)

None of these block the ABI. Each is a candidate for its own change, and each
was found by reading the code, not by running it against an attacker.

**a. The cleartext hash chain is not tamper-evident against a deliberate edit.**
`log.zig` builds the chain with `std.hash.Wyhash`, which is not a cryptographic
hash. The CRC is for accidental damage. Anyone who can write the file can
recompute the chain after an edit, so "has this been edited" is only answered
for damage, not for intent. `root.zig` promises the stronger reading. The C ABI
documents the weaker one, and `hkmsync_verify` says so. Fixing it means a
cryptographic chain (SHA-256 is in `std.crypto`) and a format bump.

**b. `LogTampered` is declared but never returned.** `log.OpenError` names it,
and its doc comment says it surfaces through `Recovery`. A writable open of an
encrypted realm with a failed tag returns `LogCorrupt`. The read-only path
reports the tag failure only through `verify`. The C ABI reconciles this in
`hkmsync_verify`, which maps an encrypted failure to `TAMPERED`. Either the
writable open should return `LogTampered` for a sealed record, or the name
should go.

**c. `Store.create` writes `realm.json` before the log opens.** If the open
fails afterwards, the directory keeps a `realm.json`. `hkmsync_realm_clone`
goes one step further: if `adoptRealm` fails after `create`, a half-made replica
keeps a random realm id, and every later sync reports `REALM_MISMATCH`. The CLI
(`cmdClone`) has the same gap. A fix is to write `realm.json` last, or to remove
the directory on failure.

**d. `wss://` is TLS plus the line protocol, not WebSocket.** `Endpoint.parse`
maps `wss://` to TLS on port 443, and `connectWith` defaults to `.line`. So a
`wss://` endpoint does not perform a WebSocket upgrade. That matches the CLI.
It is wrong for a reverse proxy that only forwards WebSocket. Not verified
against such a proxy.

**e. `LogCorrupt` maps to `HKMSYNC_ERR_CORRUPT` for both checksum and tag
failures on a writable open.** This is a deliberate reconciliation, not a bug:
the engine does not say which it was at open time. Documented in `hkmsync.h`.
