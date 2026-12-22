# hkmsync C# SDK: integration

> **The SDKs now live in their own repositories.** `sdk/csharp/` was moved out of
> this tree to
> [AlfaCode-Team/hkm-sync-csharp](https://github.com/AlfaCode-Team/hkm-sync-csharp);
> the JS, Kotlin and PHP clients are `hkm-sync-js`, `hkm-sync-kotlin` and
> `hkm-sync-php` in the same organisation. Read `sdk/csharp/...` below as a path
> inside that repository. The kernel keeps the engine (`src/sync/`) and the ABI
> header (`include/hkmsync.h`), which stays the authority: the C# repo carries a
> committed copy and its CI fails when the two differ — and that check cannot
> pass until `tools/include/hkmsync.h` is committed here and reaches `main`,
> because it is still untracked.

The .NET binding lives in `sdk/csharp/`. It wraps `include/hkmsync.h` and needs the
native library built from `src/sync/capi.zig`. This note says what the maintainer must do
to adopt it: the build step, the NuGet packaging, the changes this work needs in files
owned by others, and what was not verified.

Read `sdk/csharp/README.md` first for the one-writer rule and the thread-safety rule.

## 1. Build step for the native library

`capi-INTEGRATION.md` already proposes a `zig build hkmsync` step in `tools/build.zig`.
That step installs `libhkmsync.dylib` and `libhkmsync.a` under `zig-out/lib/`. For the
.NET package it needs one more thing: an install name. Without it the dylib's install
name is the build path, and anything linking it records that path.

Zig 0.17 exposes the field: `install_name` on `Step.Compile`
(`std/Build/Step/Compile.zig`, line 152, "(Darwin) Install name for the dylib"). The
command-line equivalent, verified here, is:

```sh
zig build-lib -dynamic -OReleaseSafe -lc -install_name @rpath/libhkmsync.dylib \
    src/sync/capi.zig -femit-bin=sdk/csharp/HkmSync/runtimes/osx-arm64/native/libhkmsync.dylib
```

Verified: `otool -D` on that output prints `@rpath/libhkmsync.dylib`. Without the flag it
prints the scratch path the build was run from.

Suggested `build.zig` shape, to be checked in your tree. It is a sketch, not run:

```zig
const hkmsync_shared = b.addLibrary(.{ /* as in capi-INTEGRATION.md */ });
hkmsync_shared.install_name = "@rpath/libhkmsync.dylib";   // Darwin only; ignored elsewhere
```

A per-platform step that writes into `sdk/csharp/HkmSync/runtimes/<rid>/native/` is the
simplest way to feed the packaging below. Each RID needs its own target, so this is one
build per platform on that platform's runner, or a cross-compile with `-Dtarget`. Only
`osx-arm64` has been built here.

## 2. NuGet packaging

`sdk/csharp/HkmSync/HkmSync.csproj` already contains the pack item:

```xml
<None Include="runtimes/osx-arm64/native/libhkmsync.dylib"
      Condition="Exists('runtimes/osx-arm64/native/libhkmsync.dylib')"
      Pack="true" PackagePath="runtimes/osx-arm64/native/" />
```

Verified: `dotnet pack` (Release) produced `HkmSync.1.0.0.nupkg` whose entries are:

```
lib/net8.0/HkmSync.dll
lib/net8.0/HkmSync.xml
runtimes/osx-arm64/native/libhkmsync.dylib
HkmSync.nuspec
```

For the other platforms, add one item per RID, with the same layout:

| RID | File | Built by |
|---|---|---|
| `osx-arm64` | `libhkmsync.dylib` | macOS runner, or this machine (verified) |
| `linux-x64` | `libhkmsync.so` | Linux runner; `zig build-lib -dynamic` with the Linux target (not built) |
| `win-x64` | `hkmsync.dll` | Windows runner; the DLL needs an import library or `-femit-implib` (not built) |

No `runtime.json` is needed for plain native assets under `runtimes/<rid>/native/`, and none
was written. Whether the .NET build copies them into a consumer's output folder was not
checked in a consumer project. The pack layout is what was verified.

Before publishing, the package needs a README and a license. `dotnet pack` warned that
the package has no readme. Add `<PackageReadmeFile>` and `<PackageLicenseExpression>`.

Codesigning: the dylib is ad-hoc signed by the Zig linker, which is enough to load here. A
Hardened Runtime or notarised consumer needs a real signature. Not done.

## 3. Changes I need in files I do not own

**a. `include/hkmsync.h`, the `locked` field of `hkmsync_stats`.** The header says:

```c
int locked;   /* nonzero: this handle holds the writer lock */
```

The engine computes it differently. `store.zig`, `stats()`, sets
`.locked = self.lock != null or self.log.options.read_only`, so a read-only handle reports
`1` too. The Zig field's own doc says `false` means only "the filesystem does not support
advisory locks". Measured: a read-only handle on a directory with a live writer returns
`locked = 1` (test `LockingTests.ReadOnlyOpenCoexistsWithTheWriter`).

Proposed header comment: `nonzero: this handle holds the writer lock, or is read-only`.

The C# binding passes the engine's value through and documents the nuance on
`RealmStats.Locked`. The header wording is what the other bindings will read, so it
should be right. This is not a bug in the engine's behaviour as far as the store is
concerned, but it is one in the contract.

**b. `capi-INTEGRATION.md`, section 2.** The `hkmsync` build step needs the `install_name`
line in section 1 above. That document is not mine, so I have not edited it.

No other shared file needs a change. `capi.zig` already reports every status the binding
maps. The C# enum and the header were compared by a test, so any drift fails
`StatusCodeTests`.

## 4. Engine observations found while binding (no change made)

- **The ABI's log cap is silent.** `hkmsync_log_page` clamps `limit` to 1000 without an
  error. The header documents this. The binding relies on it: `ReadLogPage` returns the
  capped page and a correct cursor, so paging still works above 1000. Worth a note in
  other bindings.
- **Verification failures lose their report at the ABI.** `hkmsync_verify` fills its
  report and then returns `CORRUPT` or `TAMPERED`. The C# exception carries only the
  text in `LastError`, so the first bad sequence number is in the message, not in a field.
  A binding can parse it, but the report would be cleaner in the exception.
- **`hkmsync_device_id` writes 17 bytes into a caller buffer with no length.** The header
  says the buffer "must have room for 17 bytes". The binding allocates exactly 17.

## 5. What I did NOT verify

- **Platforms.** Only macOS arm64 was built and run. The Linux and Windows library names
  (`libhkmsync.so`, `hkmsync.dll`) and their probing were not exercised.
- **.NET 8 runtime.** The library targets `net8.0`, but the only runtime on the build
  machine is .NET 11. The tests run on `net11.0`, which loads the `net8.0` library into an 11
  host. Nothing ran on an actual .NET 8 runtime.
- **Build-time generator.** `[LibraryImport]` was generated by the SDK 11 compiler. The
  .NET 8 SDK's generator was not run.
- **Trimming and AOT.** Not tested. `[LibraryImport]` is designed for both, and nothing
  here proves it.
- **Consumer install.** The NuGet archive layout was verified with `dotnet pack`. Restoring
  the package into a separate project and calling the library from there was not done.
- **TLS verification modes.** The Tls refusal (against a cleartext port) is tested. Actual
  TLS with `SelfSigned` or `Insecure`, and `CaFile`, were not exercised: no TLS server was
  built.
- **`AllowCleartextToken = true`.** Not tested. It would dial a non-loopback address.
- **Log filter partition and deep matching.** Only `Collection` and `ExcludeDevice` are
  tested. `Partition` and `Deep` pass through untested.
- **Concurrency guard under real load.** `ConcurrencyGuardTests` proves the guard refuses
  an overlapping call deterministically, by holding it. The two-thread stress test does
  not assert that an overlap happened. It asserts only that any failure is the guard's
  error. Its result is therefore weaker than a passing stress test would suggest.
- **Sync against a real peer.** The sync tests use the engine's own `Server`, started from
  the driver at `sdk/csharp/HkmSync.Tests/ServerDriver/serve.zig`, built as the README shows. They did not run against
  the `hkm` CLI or a production server.
- **Large logs and performance.** Not measured. The largest test log is 25 ops.
- **Partial-sync resume after a failure.** The header says a failed sync can be resumed. Not
  tested.
- **Encrypted sync and `LogFull` during sync.** Not tested. `LogFull` was tested on a local
  write only.
