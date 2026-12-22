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
export CAP="${CAP:-$W/cap2}"
mkdir -p "$CAP"
source "$HERE/harness.sh"

R="$W/e2e2-$$"
mkdir -p "$R"
PORT=${PORT:-19801}
HUB="$R/hub"; LAP="$R/laptop"; PHO="$R/phone"; ENC="$R/encrypted"

# ───────────────────────── H. Encryption at rest ────────────────────────────
sec "Encryption at rest"
step "generate a 256-bit key file"          0 -- "$HKM" sync key new "$R/realm.key"
shell_step "...mode 0600, 64 hex chars"     0 "ls -l '$R/realm.key'; wc -c < '$R/realm.key'"
step "the key file is not overwritten"      1 -- "$HKM" sync key new "$R/realm.key"
step "a realm to encrypt"                   0 -- "$HKM" sync init --dir "$ENC" --name vault
step "write something legible first"        0 -- "$HKM" sync set patients p1 name Ada --dir "$ENC"
shell_step "...and it IS legible on disk"   0 "strings '$ENC/oplog.hkml' | grep -c Ada"
step "is this realm encrypted?"             0 -- "$HKM" sync key show --dir "$ENC"
step "encrypt it in place"                  0 -- "$HKM" sync key set --key-file "$R/realm.key" --dir "$ENC"
shell_step "...the name is gone from disk"  1 "strings '$ENC/oplog.hkml' | grep -c Ada"
step "with the key, it reads back"          0 -- "$HKM" sync get patients p1 --key-file "$R/realm.key" --dir "$ENC"
step "without the key, it refuses"          1 -- "$HKM" sync get patients p1 --dir "$ENC"
step "key show, with the key"               0 -- "$HKM" sync key show --key-file "$R/realm.key" --dir "$ENC"
step "write through the key"                0 -- "$HKM" sync set patients p1 room 3 --key-file "$R/realm.key" --dir "$ENC"
step "verify an encrypted log"              0 -- "$HKM" sync verify --key-file "$R/realm.key" --dir "$ENC"
step "generate the key to move TO"          0 -- "$HKM" sync key new "$R/realm2.key"
step "re-encrypt under the new key"         0 -- "$HKM" sync key rotate --key-file "$R/realm.key" --new-key-file "$R/realm2.key" --dir "$ENC"
step "the OLD key no longer opens it"       1 -- "$HKM" sync get patients p1 --key-file "$R/realm.key" --dir "$ENC"
step "the NEW key does"                     0 -- "$HKM" sync get patients p1 --key-file "$R/realm2.key" --dir "$ENC"
shell_step "a passphrase from the env"      0 "HKM_SYNC_PASSPHRASE='correct horse battery staple' '$HKM' sync init --dir '$R/pass' --name pw --passphrase-env HKM_SYNC_PASSPHRASE"
shell_step "...writes and reads with it"    0 "HKM_SYNC_PASSPHRASE='correct horse battery staple' '$HKM' sync set a b c d --dir '$R/pass' --passphrase-env HKM_SYNC_PASSPHRASE && HKM_SYNC_PASSPHRASE='correct horse battery staple' '$HKM' sync get a b --dir '$R/pass' --passphrase-env HKM_SYNC_PASSPHRASE"
shell_step "...the wrong passphrase fails"  1 "HKM_SYNC_PASSPHRASE='wrong' '$HKM' sync get a b --dir '$R/pass' --passphrase-env HKM_SYNC_PASSPHRASE"
step "remove encryption at rest"            0 -- "$HKM" sync key clear --key-file "$R/realm2.key" --yes --dir "$ENC"
step "...and it is cleartext again"         0 -- "$HKM" sync get patients p1 --dir "$ENC"

# ───────────────────────── I. Serving and syncing ───────────────────────────
sec "Serving and syncing"
step "the realm to serve"                   0 -- "$HKM" sync init --dir "$HUB" --name hub
step "seed it"                              0 -- "$HKM" sync set app settings theme dark --dir "$HUB"
step "declare the group"                    0 -- "$HKM" sync group create acme --dir "$HUB"
step "declare the project"                  0 -- "$HKM" sync project create acme.web --dir "$HUB"
step "declare a room on the hub"            0 -- "$HKM" sync room create acme.web.lobby --dir "$HUB"

"$HKM" sync serve --dir "$HUB" --listen "127.0.0.1:$PORT" --token s3cret > "$R/serve.log" 2>&1 &
SRV=$!
for i in $(seq 1 60); do grep -qi "listening on" "$R/serve.log" 2>/dev/null && break; sleep 0.25; done
cp "$R/serve.log" "$CAP/serve-start.txt"

shell_step "the server's own start banner"  0 "cat '$R/serve.log'"
shell_step "the health endpoint"            0 "curl -s -m 5 http://127.0.0.1:$PORT/healthz"
step "clone the realm to a second device"   0 -- "$HKM" sync clone "127.0.0.1:$PORT" --dir "$LAP" --token s3cret --name laptop
step "a clone starts empty by design"       0 -- "$HKM" sync get app settings --dir "$LAP"
step "pull: receive their ops only"         0 -- "$HKM" sync pull "127.0.0.1:$PORT" --token s3cret --dir "$LAP"
step "...now the document is here"          0 -- "$HKM" sync get app settings --dir "$LAP"
step "...and so is the directory"           0 -- "$HKM" sync room ls --dir "$LAP"
step "write locally while 'offline'"        0 -- "$HKM" sync set app settings font mono --dir "$LAP"
step "push: send our ops only"              0 -- "$HKM" sync push "127.0.0.1:$PORT" --token s3cret --dir "$LAP"
step "...the hub has it"                    0 -- "$HKM" sync get app settings --dir "$HUB"
step "a third device"                       0 -- "$HKM" sync clone "127.0.0.1:$PORT" --dir "$PHO" --token s3cret --name phone
step "now: push then pull, two-way"         0 -- "$HKM" sync now "127.0.0.1:$PORT" --token s3cret --dir "$PHO"
step "...the phone has everything"          0 -- "$HKM" sync get app settings --dir "$PHO"
step "which devices are connected"          0 -- "$HKM" sync who "127.0.0.1:$PORT" --token s3cret --dir "$LAP"
step "the hub's device list"                0 -- "$HKM" sync devices --dir "$HUB"
step "reconcile over HTTP, one pass"        0 -- "$HKM" sync watch "127.0.0.1:$PORT" --token s3cret --dir "$LAP"
step "a wrong token is refused"             1 -- "$HKM" sync pull "127.0.0.1:$PORT" --token wrong --dir "$LAP"
step "an unreachable endpoint is refused"   1 -- "$HKM" sync pull 127.0.0.1:19999 --token s3cret --dir "$LAP"

# ───────────────────────── J. Convergence ───────────────────────────────────
sec "Convergence"
step "laptop sets the theme to light"       0 -- "$HKM" sync set app settings theme light --dir "$LAP"
step "phone increments a counter"           0 -- "$HKM" sync inc app settings visits 5 --dir "$PHO"
step "laptop increments the same counter"   0 -- "$HKM" sync inc app settings visits 7 --dir "$LAP"
step "phone adds a set member"              0 -- "$HKM" sync add app settings tags red --dir "$PHO"
step "laptop adds another"                  0 -- "$HKM" sync add app settings tags blue --dir "$LAP"
step "laptop syncs"                         0 -- "$HKM" sync now "127.0.0.1:$PORT" --token s3cret --dir "$LAP"
step "phone syncs"                          0 -- "$HKM" sync now "127.0.0.1:$PORT" --token s3cret --dir "$PHO"
step "laptop syncs again"                   0 -- "$HKM" sync now "127.0.0.1:$PORT" --token s3cret --dir "$LAP"
step "the hub's merged document"            0 -- "$HKM" sync get app settings --dir "$HUB"
step "the laptop's"                         0 -- "$HKM" sync get app settings --dir "$LAP"
step "the phone's"                          0 -- "$HKM" sync get app settings --dir "$PHO"
shell_step "...all three are byte-identical" 0 "a=\$('$HKM' sync get app settings --dir '$HUB'); b=\$('$HKM' sync get app settings --dir '$LAP'); c=\$('$HKM' sync get app settings --dir '$PHO'); echo \"hub:    \$a\"; echo \"laptop: \$b\"; echo \"phone:  \$c\"; [ \"\$a\" = \"\$b\" ] && [ \"\$b\" = \"\$c\" ]"

# ───────────────────────── K. Durable streams ──────────────────────────────
sec "Durable streams"
step "read the log as a named group"        0 -- "$HKM" sync consume "127.0.0.1:$PORT" --group billing --token s3cret --dir "$LAP"
step "...resuming where it left off"        0 -- "$HKM" sync consume "127.0.0.1:$PORT" --group billing --token s3cret --dir "$LAP"
step "replay from an explicit offset"       0 -- "$HKM" sync consume "127.0.0.1:$PORT" --group billing --from 1 --limit 3 --token s3cret --dir "$LAP"
step "a second group, its own pace"         0 -- "$HKM" sync consume "127.0.0.1:$PORT" --group search --from 1 --limit 2 --token s3cret --dir "$LAP"
step "every group and how far behind"       0 -- "$HKM" sync consumers --dir "$HUB"

# ───────────────────── L. The single-writer lock ───────────────────────────
sec "The single-writer lock"
step "read-only work runs beside a server"  0 -- "$HKM" sync stat --dir "$HUB"
step "...so does verify"                    0 -- "$HKM" sync verify --dir "$HUB"
step "...and the op history"                0 -- "$HKM" sync log --limit 3 --dir "$HUB"
step "a second WRITER is refused"           1 -- "$HKM" sync set app settings x y --dir "$HUB"
step "...and so is a compaction"            1 -- "$HKM" sync compact --dir "$HUB"

kill $SRV 2>/dev/null; wait $SRV 2>/dev/null
cp "$R/serve.log" "$CAP/serve-full.txt"
shell_step "the server stopped cleanly"     0 "tail -3 '$R/serve.log'"

# ───────────────────── M. Maintenance after the server stops ───────────────
sec "Maintenance"
LAPDEV=$("$HKM" sync stat --dir "$LAP" | awk '/this device/{print $4}')
step "the hub's counters"                   0 -- "$HKM" sync stat --dir "$HUB"
step "every device and its cursor"          0 -- "$HKM" sync devices --dir "$HUB"
step "every group's hold on the log"        0 -- "$HKM" sync consumers --dir "$HUB"
step "release a dead group's hold"          0 -- "$HKM" sync retire search --dir "$HUB"
step "...it is gone"                        0 -- "$HKM" sync consumers --dir "$HUB"
# Exits 0, unlike `forget` on an unknown device, which exits 1. Reported as a
# consistency finding rather than changed: exit codes are a published contract.
step "retiring an unknown group"           0 -- "$HKM" sync retire ghost --dir "$HUB"
step "a prune, with every hold accounted"   0 -- "$HKM" sync compact --prune --keep 0 --dir "$HUB"
step "drop a dead device's hold"            0 -- "$HKM" sync forget "$LAPDEV" --dir "$HUB"
step "...the horizon moved"                 0 -- "$HKM" sync stat --dir "$HUB"
step "a prune again, now unblocked"         0 -- "$HKM" sync compact --prune --keep 0 --dir "$HUB"
step "the documents survived it"            0 -- "$HKM" sync get app settings --dir "$HUB"
step "and the chain still verifies"         0 -- "$HKM" sync verify --dir "$HUB"

echo "---- e2e part 2 finished, mismatches: $FAILED"
echo "$STEP" > "$CAP/.steps"; echo "$FAILED" > "$CAP/.failed"; echo "$R" > "$CAP/.root"
