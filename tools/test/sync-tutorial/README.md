# The hkm sync tutorial run

Builds `hkm-sync-tutorial.pdf`: a worked build of a real project on `hkm sync`,
in JavaScript, PHP and Android/Kotlin, with four devices — three online, one in
a village with no signal — and every path the data can take between them.

Nothing in the PDF is written from memory. Terminal panes are verbatim pty
captures with their real exit status; code listings are read off disk at build
time, so a listing cannot drift from the file that ran; screenshots are headless
Chrome captures of the browser replica taken *during* the run.

## Build it

```
./demo.sh          # the four-device scenario      → work/cap, work/shots
PTY=1 ./quickstart.sh   # the three language quickstarts → work/qs
python3 report.py       # → work/report/hkm-sync-tutorial.html

"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless \
  --disable-gpu --no-pdf-header-footer \
  --print-to-pdf=work/report/hkm-sync-tutorial.pdf \
  file://$PWD/work/report/hkm-sync-tutorial.html
```

Both scripts print `mismatches: 0` when every step exited as expected. A
non-zero count means a step's exit status changed and the prose above it may now
be wrong — fix the cause, do not adjust the expectation.

## What has to be on the machine

| Needed for | What |
|---|---|
| the engine | `tools/zig-out/bin/hkm` — `cd tools && zig build` |
| the PHP device | `php` 8.4+ with `ext-curl` |
| the Kotlin device | a JDK, and `cd tools/sdk/kotlin && ./gradlew :sync-demo:installDist` |
| the browser device | Google Chrome, driven over CDP on port 9222 |
| the static server | `node`, serving `tools/sdk/js` on port 8080 |

Ports used: 9811 (hub), 9812 (the field tablet's link), 9814 (the supervisor's
laptop), 9815 (the quickstart realm), 8080 (static), 9222 (CDP).

## The pieces

| File | What it is |
|---|---|
| `demo.sh` | the four-device scenario, 84 captured steps |
| `quickstart.sh` | the three language quickstarts against one fresh realm |
| `lib.sh` | paths, the four device wrappers, `web()`, `wait_for_port` |
| `link.mjs` | a TCP forwarder that *is* the field tablet's link; killing it is how the tablet goes offline |
| `shot.mjs` | drives headless Chrome over CDP: navigate, wait on an expression, screenshot |
| `figures.py` | the four SVG figures, hand-authored |
| `report.py` | assembles the HTML |

The capture harness itself is shared with the feature-test run:
`../sync-feature/harness.sh` and `../sync-feature/ansi2html.py`.

## Two traps worth knowing

**A stray Chrome steals the CDP port.** If any Chrome is already listening on
9222, `shot.mjs` drives *that* profile and the screenshots come out of a page
you were not looking at. `demo.sh` kills anything on the port first; if you are
debugging by hand, do the same.

**The devices are shell wrappers.** `nurse`, `api`, `tablet` and `hub` are
one-line scripts written into `work/bin`, so a transcript reads as the device
that ran the command rather than as a hundred-character invocation. They are not
on your `PATH` outside the run.
