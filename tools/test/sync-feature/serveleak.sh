#!/bin/bash
# Where this run keeps its realms, captures and logs. Override with HKMTEST_DIR.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
W="${HKMTEST_DIR:-$HERE/work}"
mkdir -p "$W/bin"
for f in harness.sh e2e.sh e2e2.sh e2e3.sh leakrun.sh macleaks.sh serveleak.sh ansi2html.py report.py; do
  [ -e "$W/bin/$f" ] || ln -sf "$HERE/$f" "$W/bin/$f" 2>/dev/null || true
done
BIN="$1"
D="$W/srvleak-$$"; mkdir -p "$D"
"$BIN" sync init --dir "$D/r" --name x >/dev/null 2>&1
HKM_MEM_STRICT=1 "$BIN" sync serve --dir "$D/r" --listen 127.0.0.1:19899 > "$D/out" 2>&1 &
P=$!
for i in $(seq 1 80); do grep -qi "ctrl-c to stop" "$D/out" 2>/dev/null && break; sleep 0.25; done
kill -INT $P
wait $P; echo "exit=$?"
grep -i 'leak' "$D/out" | head -3
