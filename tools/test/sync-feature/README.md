# `hkm sync` feature harness

What produced `tools/docs/hkm-sync-feature-test.pdf`: every command this engine
offers, run for real against realms on disk and sockets on real ports, with the
output and the exit status kept.

## Running it

```sh
cd tools && zig build -Doptimize=ReleaseSafe       # the binary under test
cd test/sync-feature
bash e2e.sh && bash e2e2.sh && bash e2e3.sh        # 193 steps
```

Each script prints `mismatches: 0` when every step's exit status matched the one
it was written to expect — refusals included, since a good third of these steps
exist to check that the tool says no.

Everything lands under `work/`, or `$HKMTEST_DIR` if you set one. `$HKM` points
at `../../zig-out/bin/hkm` unless you override it.

## Memory

```sh
cd tools && zig build -Doptimize=Debug -p /tmp/hkm-dbg
cd test/sync-feature
HKM_DEBUG=/tmp/hkm-dbg/bin/hkm bash leakrun.sh     # every step, HKM_MEM_STRICT=1
bash macleaks.sh                                   # macOS `leaks`, release build
bash serveleak.sh <binary>                         # proves the detector fires
```

`leakrun.sh` re-runs all three parts against a `Debug` build with
`HKM_MEM_STRICT=1`, which turns an unfreed allocation into exit status 70. Note
what that does *not* cover: every ordinary verb runs on a per-command arena that
hands everything back at exit, so a clean result there is weak evidence. The leak
surface that matters is `hkm sync serve`, which runs on a real allocator for
weeks — `macleaks.sh` is the measurement that speaks to the shipping build, and
`serveleak.sh` is how the detector itself was proven, by injecting a leak and
watching the status change.

## Rebuilding the report

```sh
PTY=1 CAP=$PWD/work/shot1 bash e2e.sh
PTY=1 CAP=$PWD/work/shot2 bash e2e2.sh
PTY=1 CAP=$PWD/work/shot3 bash e2e3.sh
python3 report.py
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless \
  --no-pdf-header-footer --print-to-pdf=../../docs/hkm-sync-feature-test.pdf \
  "file://$PWD/work/report/hkm-sync-feature-test.html"
```

`PTY=1` runs each command through a pseudo-terminal so the tool emits the colours
it emits for a person; `ansi2html.py` turns those back into print. There is no
colour-forcing flag on `hkm sync` — see §5.3 of the report.

## The prose

Section introductions live in `report.py` as a dict keyed by `(part, section)`.
Add a step and it appears in the PDF with no other change; add a section and give
it an entry there, or it renders with its steps and no introduction.
