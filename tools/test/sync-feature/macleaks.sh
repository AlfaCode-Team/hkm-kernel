#!/bin/bash
# macOS `leaks` against the SHIPPING (ReleaseSafe) binary, which has no
# DebugAllocator: this is the only leak evidence that covers what users run.
set -u
# Where this run keeps its realms, captures and logs. Override with HKMTEST_DIR.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
W="${HKMTEST_DIR:-$HERE/work}"
mkdir -p "$W/bin"
for f in harness.sh e2e.sh e2e2.sh e2e3.sh leakrun.sh macleaks.sh serveleak.sh ansi2html.py report.py; do
  [ -e "$W/bin/$f" ] || ln -sf "$HERE/$f" "$W/bin/$f" 2>/dev/null || true
done
HKM="${HKM:-$HERE/../../zig-out/bin/hkm}"
D="$W/macleak-$$"; mkdir -p "$D"
"$HKM" sync init --dir "$D/hub" --name hub >/dev/null
"$HKM" sync set app settings theme dark --dir "$D/hub" >/dev/null
"$HKM" sync serve --dir "$D/hub" --listen 127.0.0.1:19888 --token s3cret > "$D/serve.log" 2>&1 &
P=$!
for i in $(seq 1 80); do grep -qi "ctrl-c to stop" "$D/serve.log" 2>/dev/null && break; sleep 0.25; done
echo "server pid $P"
echo "=== baseline ==="
leaks $P 2>&1 | tail -4

# Real work: clone, sync, consume, who, health — sixty times over.
"$HKM" sync clone 127.0.0.1:19888 --dir "$D/cli" --token s3cret --name laptop >/dev/null 2>&1
for i in $(seq 1 60); do
  "$HKM" sync set app settings "k$i" "v$i" --dir "$D/cli" >/dev/null 2>&1
  "$HKM" sync now 127.0.0.1:19888 --token s3cret --dir "$D/cli" >/dev/null 2>&1
  curl -s -m 3 http://127.0.0.1:19888/healthz >/dev/null 2>&1
done
"$HKM" sync consume 127.0.0.1:19888 --group g --token s3cret --dir "$D/cli" >/dev/null 2>&1
"$HKM" sync who 127.0.0.1:19888 --token s3cret --dir "$D/cli" >/dev/null 2>&1
echo "=== after 60 sync cycles, 60 writes, 60 health probes, a stream read and a presence probe ==="
leaks $P 2>&1 | tail -6
echo "=== resident size ==="
ps -o rss=,vsz= -p $P | awk '{printf "  RSS %.1f MiB\n", $1/1024}'
kill -INT $P; wait $P 2>/dev/null
echo "DIR=$D"
