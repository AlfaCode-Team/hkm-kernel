# sync-manual — the install-to-production manual, built by running it

`manual.sh` is the manual. It runs every command the document shows, in the
order the document shows them, against a real `hkm` binary and a real server,
and records each one's command line, combined output and exit status.
`report.py` reads those captures and lays them out. **No command or output in
the PDF is typed by hand**, so the document cannot describe behaviour the engine
does not have — if a command changes, the next build changes with it.

```
bash manual.sh          # ~2 minutes; must end with "manual mismatches: 0"
python3 report.py       # work/report/manual.html
# then render:
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless \
  --disable-gpu --print-to-pdf="$PWD/work/report/hkm-sync-manual.pdf" \
  --no-pdf-header-footer --virtual-time-budget=20000 \
  "file://$PWD/work/report/manual.html"
```

## What is where

| File | What it is |
|---|---|
| `manual.sh` | the 173 steps, in 20 chapters, each with its EXPECTED exit status |
| `lib.sh` | paths, ports, the `hkm` wrapper that carries `HKM_SYNC_DIR`, server start/stop |
| `report.py` | captures → one printable HTML file; the prose lives here |
| `work/` | wiped and rebuilt on every run; nothing outside it is written |
| `work/cap/` | `NNN.cmd`, `NNN.out`, `NNN.rc` per step, plus `index.tsv` |

## The rules this harness keeps

* **`manual mismatches: 0` or the document is not built.** Every `step` names the
  exit status it expects. A refusal that stops refusing, or a command that starts
  failing, fails the run — the document can never drift into describing something
  that no longer happens.
* **Nothing is written outside `work/`.** The manual tells the reader to export
  `HKM_SYNC_DIR` and to put a unit file in `/etc`; the harness shows what those
  look like without installing anything. It does not touch a shell profile.
* **Secrets never reach the document.** `report.py` collects every 64-hex secret
  from the places it appears with clean boundaries (`--token X`, `cred issue`'s
  one `secret` line) and replaces it literally everywhere, including inside an
  nginx log line where no boundary rule could find its edges. Home directories
  are replaced too; the built HTML contains zero `/Users/` strings.
* **The prose makes no claim the pane beside it does not show.** Where something
  was *not* verified here — the systemd unit was never started, because this is
  macOS — the document says so in those words.

## Needs on the build machine

`zig` (the pinned version, `tools/ci/setup-zig.sh`), `openssl`, `nginx` built
`--with-stream` and `--with-http_ssl_module`, `curl`, `plutil`, Python 3, and
headless Chrome for the PDF. `ansi2html.py` comes from `../sync-feature/`.

## Related documents

| Document | Built by | What it is for |
|---|---|---|
| `docs/hkm-sync-manual.pdf` | this directory | install → production, every step run |
| `docs/hkm-sync-tutorial.pdf` | `../sync-tutorial/` | putting it in a JS/PHP/Android project |
| `docs/hkm-sync-feature-test.pdf` | `../sync-feature/` | every feature, exercised |
| `docs/hkm-sync.md` | hand-written | the specification |
| `docs/hkm-sync-production-rules.md` | hand-written | the rules and the reasoning |
