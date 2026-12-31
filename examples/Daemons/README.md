# Daemons

A module that needs a sidecar process (a message bus, a search engine)
declares it in `module.json` `daemon`: an exact version, an https URL
template, a sha256 pinned PER PLATFORM, a config template, service argv. The
kernel's provisioning (`hkm cli daemon:install`) refuses an unpinned platform,
refuses a download whose digest does not match, renders the config (every
`{token}` must resolve) and writes — never installs — a systemd unit or
launchd plist.

**Why it matters:** the checksum is committed and reviewed with the module,
not fetched beside the binary, so there is no unverified path.

## Files

| File | Role |
|---|---|
| `module.json` | The `daemon` block (linux-amd64, linux-arm64, darwin-arm64 pinned; darwin-amd64 deliberately not) |
| `daemon/relay.conf` | The config template |
| `DaemonController.php` | `/daemon/spec`, `/daemon/unit`, `/daemon/config` — previews, nothing written |
| `Tests/DaemonsTest.php` | Spec parsing, refusals, a tampered download, config and unit rendering |
| `Tests/ScriptedDownloader.php` | A `Downloader` that serves test bytes, so tampering needs no network |

Platforms are always named with `Platform::of('Linux', 'x86_64')`:
`Platform::current()` refuses Windows by design. The real extract/install
(POSIX `tar`, an executable binary) is not run here; the tampered-download
test needs `tar` on PATH only because the installer checks for it first, and
skips with that reason otherwise. The URLs point at `example.test`: nothing
is ever downloaded.

## Run it

```sh
hkm run examples/Daemons
# or: php -S 127.0.0.1:8000 -t examples/Daemons/app/public examples/Daemons/app/public/index.php
```

```sh
curl "http://127.0.0.1:8000/daemon/spec?os=linux&arch=x86_64"
curl "http://127.0.0.1:8000/daemon/spec?os=darwin&arch=x86_64"   # 422: no pinned checksum
curl "http://127.0.0.1:8000/daemon/unit?os=linux&user=hkm"       # systemd unit
curl "http://127.0.0.1:8000/daemon/unit?os=darwin"               # launchd plist
curl "http://127.0.0.1:8000/daemon/config?port=5222"
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter Daemons
```
