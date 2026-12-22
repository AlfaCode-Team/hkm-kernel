#!/bin/bash
set -u
# Where this run keeps its realms, captures and logs. Override with HKMTEST_DIR.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
W="${HKMTEST_DIR:-$HERE/work}"
mkdir -p "$W/bin"
for f in harness.sh e2e.sh e2e2.sh e2e3.sh leakrun.sh macleaks.sh serveleak.sh ansi2html.py report.py; do
  [ -e "$W/bin/$f" ] || ln -sf "$HERE/$f" "$W/bin/$f" 2>/dev/null || true
done
HKM="${HKM:-$HERE/../../zig-out/bin/hkm}"
export CAP="${CAP:-$W/cap3}"
mkdir -p "$CAP"
source "$HERE/harness.sh"

R="$W/e2e3-$$"; mkdir -p "$R"
HUB="$R/hub"; SOCK="$R/hub.sock"; PORT=19811

"$HKM" sync init --dir "$HUB" --name hub >/dev/null
"$HKM" sync group create acme --dir "$HUB" >/dev/null
"$HKM" sync project create acme.web --dir "$HUB" >/dev/null
"$HKM" sync room create acme.web.lobby --dir "$HUB" >/dev/null
"$HKM" sync set app settings theme dark --dir "$HUB" >/dev/null
"$HKM" sync set notes a body one --dir "$HUB" --scope acme.web.lobby >/dev/null
"$HKM" sync set other b body two --dir "$HUB" --scope beta.web.lobby >/dev/null

# ───────────────────── N. Safety rails on binding ──────────────────────────
sec "Safety rails on binding"
step "a public port with no token is refused" 1 -- "$HKM" sync serve --dir "$HUB" --listen 0.0.0.0:19877
shell_step "...with a token but no TLS, still refused" 1 "timeout 6 '$HKM' sync serve --dir '$HUB' --listen 0.0.0.0:19877 --token s3cret"
shell_step "...and --insecure-cleartext says you meant it" 0 "timeout 4 '$HKM' sync serve --dir '$HUB' --listen 0.0.0.0:19877 --token s3cret --insecure-cleartext; true"

# ───────────────────── O. Backup ───────────────────────────────────────────
sec "Backup"
"$HKM" sync serve --dir "$HUB" --listen "127.0.0.1:$PORT" --socket "$SOCK" --token s3cret --origin https://app.example.com --partition-token "acme:acme-secret" --idle 300 > "$R/serve.log" 2>&1 &
SRV=$!
for i in $(seq 1 60); do grep -qi "ctrl-c to stop" "$R/serve.log" 2>/dev/null && break; sleep 0.25; done

shell_step "the server's banner, fully configured" 0 "cat '$R/serve.log'"
step "copy the realm while it is serving"    0 -- "$HKM" sync backup "$R/backup" --dir "$HUB"
shell_step "...what the copy holds"          0 "ls -1 '$R/backup'"
step "the copy verifies on its own"          0 -- "$HKM" sync verify --dir "$R/backup"
step "...and answers the same questions"     0 -- "$HKM" sync get app settings --dir "$R/backup"
step "a backup never overwrites a realm"     1 -- "$HKM" sync backup "$R/backup" --dir "$HUB"
step "a backup needs a destination"          1 -- "$HKM" sync backup --dir "$HUB"

# ───────────────────── P. Transports ───────────────────────────────────────
sec "Transports"
shell_step "HTTP: the health endpoint"       0 "curl -s -m 5 http://127.0.0.1:$PORT/healthz"
shell_step "HTTP: an allowed browser origin" 0 "curl -s -m 5 -D - -o /dev/null -H 'Origin: https://app.example.com' http://127.0.0.1:$PORT/healthz | grep -i 'access-control-allow-origin'"
shell_step "HTTP: an origin that was not allowed" 1 "curl -s -m 5 -D - -o /dev/null -H 'Origin: https://evil.example.com' http://127.0.0.1:$PORT/healthz | grep -i 'access-control-allow-origin'"
step "the unix socket, by path"              0 -- "$HKM" sync clone "unix:$SOCK" --dir "$R/viaunix" --token s3cret --name unixpeer
step "...and it syncs over it"               0 -- "$HKM" sync now "unix:$SOCK" --token s3cret --dir "$R/viaunix"
step "...with the data"                      0 -- "$HKM" sync get app settings --dir "$R/viaunix"
step "a bare path is a unix socket too"      0 -- "$HKM" sync who "$SOCK" --token s3cret --dir "$R/viaunix"

# ───────────────────── Q. Scoped tokens ────────────────────────────────────
sec "Scoped tokens"
step "a scope token clones its own subtree"  0 -- "$HKM" sync clone "127.0.0.1:$PORT" --dir "$R/tenant" --token acme-secret --name tenant --scope acme
step "...and pulls what it may see"          0 -- "$HKM" sync now "127.0.0.1:$PORT" --token acme-secret --dir "$R/tenant" --scope acme
step "...the scope it was granted"           0 -- "$HKM" sync get notes a --dir "$R/tenant" --scope acme.web.lobby
step "...and NOT another tenant's"           0 -- "$HKM" sync get other b --dir "$R/tenant" --scope beta.web.lobby
step "...nor the realm-wide documents"       0 -- "$HKM" sync get app settings --dir "$R/tenant"
step "a scope token cannot drive a stream"   1 -- "$HKM" sync consume "127.0.0.1:$PORT" --group t --token acme-secret --dir "$R/tenant"

kill $SRV 2>/dev/null; wait $SRV 2>/dev/null

# ───────────────────── R. The HTTP bridge, refused ─────────────────────────
sec "Serving without the HTTP bridge"
"$HKM" sync serve --dir "$HUB" --listen "127.0.0.1:$PORT" --token s3cret --no-http > "$R/serve2.log" 2>&1 &
SRV2=$!
for i in $(seq 1 60); do grep -qi "ctrl-c to stop" "$R/serve2.log" 2>/dev/null && break; sleep 0.25; done
shell_step "--no-http: the banner says so"   0 "grep -i transports '$R/serve2.log'"
shell_step "--no-http: /healthz is gone"     22 "curl -s -m 5 --fail http://127.0.0.1:$PORT/healthz"
step "...but the line protocol still works"  0 -- "$HKM" sync now "127.0.0.1:$PORT" --token s3cret --dir "$R/viaunix"
kill $SRV2 2>/dev/null; wait $SRV2 2>/dev/null

# ───────────────────── S. Membership enforced ──────────────────────────────
sec "Membership enforced"
STRANGER=$("$HKM" sync cred issue stranger --dir "$HUB" | awk '/secret/{print $3}')
"$HKM" sync serve --dir "$HUB" --listen "127.0.0.1:$PORT" --token s3cret --require-membership > "$R/serve3.log" 2>&1 &
SRV3=$!
for i in $(seq 1 60); do grep -qi "ctrl-c to stop" "$R/serve3.log" 2>/dev/null && break; sleep 0.25; done
shell_step "the banner says it is enforced"  0 "grep -i membership '$R/serve3.log'"
step "the realm token is the operator's, and is let in" 0 -- "$HKM" sync watch "127.0.0.1:$PORT" --token s3cret --room acme.web.lobby --dir "$R/viaunix"
shell_step "a device credential that is NOT a member is refused" 1 "'$HKM' sync watch 127.0.0.1:$PORT --token '$STRANGER' --room acme.web.lobby --dir '$R/viaunix'"
shell_step "...and it cannot read the room either" 1 "'$HKM' sync pull 127.0.0.1:$PORT --token '$STRANGER' --dir '$R/viaunix'"
kill $SRV3 2>/dev/null; wait $SRV3 2>/dev/null

# ───────────────────── T. Device credentials as tokens ─────────────────────
sec "Device credentials as tokens"
SECRET=$("$HKM" sync cred issue pipeline --dir "$HUB" | awk '/secret/{print $3}')
RO=$("$HKM" sync cred issue readonly --read-only --dir "$HUB" | awk '/secret/{print $3}')
"$HKM" sync serve --dir "$HUB" --listen "127.0.0.1:$PORT" --token s3cret > "$R/serve4.log" 2>&1 &
SRV4=$!
for i in $(seq 1 60); do grep -qi "ctrl-c to stop" "$R/serve4.log" 2>/dev/null && break; sleep 0.25; done
shell_step "a credential's secret authenticates" 0 "'$HKM' sync now 127.0.0.1:$PORT --token '$SECRET' --dir '$R/viaunix'"
shell_step "a read-only credential may read"     0 "'$HKM' sync pull 127.0.0.1:$PORT --token '$RO' --dir '$R/viaunix'"
shell_step "...and may NOT write"                1 "'$HKM' sync set app settings sneaky yes --dir '$R/viaunix' && '$HKM' sync push 127.0.0.1:$PORT --token '$RO' --dir '$R/viaunix'"
step "revoke it on the running server"        0 -- "$HKM" sync cred revoke readonly --dir "$HUB"
shell_step "...and it stops working at once"  1 "'$HKM' sync pull 127.0.0.1:$PORT --token '$RO' --dir '$R/viaunix'"
kill $SRV4 2>/dev/null; wait $SRV4 2>/dev/null

# ───────────────────── U. A damaged log ────────────────────────────────────
sec "A damaged log"
cp -R "$HUB" "$R/damaged"
shell_step "corrupt one byte in the middle"  0 "python3 -I -c \"
import io,sys
p=sys.argv[1]
b=bytearray(io.open(p,'rb').read())
at=len(b)//2
b[at]^=0xff
io.open(p,'wb').write(bytes(b))
print('flipped byte', at, 'of', len(b))
\" '$R/damaged/oplog.hkml'"
step "verify finds it and refuses to write"  1 -- "$HKM" sync verify --dir "$R/damaged"
step "a write is refused while it is broken" 1 -- "$HKM" sync set app settings x y --dir "$R/damaged"
step "truncate to the good prefix"           0 -- "$HKM" sync verify --repair --dir "$R/damaged"
step "...and it verifies again"              0 -- "$HKM" sync verify --dir "$R/damaged"
step "...and accepts writes again"           0 -- "$HKM" sync set app settings x y --dir "$R/damaged"

# ───────────────────── V. Ceilings ─────────────────────────────────────────
sec "Ceilings"
step "a tiny log ceiling is honoured"        0 -- "$HKM" sync init --dir "$R/tiny" --name tiny --max-log-mb 1
shell_step "...stat reports it"              0 "'$HKM' sync stat --dir '$R/tiny' --max-log-mb 1 | grep -i 'log size'"

echo "---- e2e part 3 finished, mismatches: $FAILED"
echo "$STEP" > "$CAP/.steps"; echo "$FAILED" > "$CAP/.failed"; echo "$R" > "$CAP/.root"
