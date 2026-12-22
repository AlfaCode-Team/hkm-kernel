#!/bin/bash
# Every step of the manual, run for real and captured.
#
# Read this file as the manual's source of truth: if a command here changes, the
# document changes with it, because report.py reads these captures and never
# re-types a command or an output.
#
# Nothing is written outside $WORK. The manual tells a reader to export
# HKM_SYNC_DIR in their own shell and to put a unit file in /etc; this script
# shows what those look like without installing anything.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${HKMMAN_DIR:-$HERE/work}"
rm -rf "$WORK"
mkdir -p "$WORK/run" "$WORK/etc" "$WORK/log"
source "$HERE/lib.sh"
make_hkm
trap stop_all EXIT
export PTY=1

# A long token, made the way the manual tells you to make one.
TOKEN="$(openssl rand -hex 32)"
printf '%s' "$TOKEN" > "$WORK/etc/realm.token"
chmod 600 "$WORK/etc/realm.token"

devid() { "$HKM" sync stat --dir "$1" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | awk '/this device/ {print $NF}'; }

# ══════════════════════════ 1. install ══════════════════════════
sec "Installing"

step "which toolchain builds it" 0 -- zig version
step "build a release binary" 0 -- bash -c "cd '$TOOLS' && zig build --release=safe --prefix '$WORK/opt' 2>&1 | tail -5; ls -la '$WORK/opt/bin'"
step "it runs, and says what it can do" 0 -- "$WORK/opt/bin/hkm" sync --help
step "the version you are running" 0 -- "$HKM" --version

# ══════════════════════════ 2. first realm ══════════════════════════
sec "Your first realm"

step "create it" 0 -- "$HKM" sync init --dir "$REALM" --name acme-triage
step "a realm is a directory" 0 -- ls -la "$REALM"
step "...and this is all the state there is" 0 -- cat "$REALM/realm.json"
step "name it once, instead of --dir on every line" 0 -- env HKM_SYNC_DIR="$REALM" "$HKM" sync stat
step "what the realm knows about itself" 0 -- hkm sync stat
step "a second init is refused — overwriting an identity orphans every op under it" 1 -- "$HKM" sync init --dir "$REALM" --name acme-triage

# ══════════════════════════ 3. writing and reading ══════════════════════════
sec "Writing and reading"

step "declare the group" 0 -- hkm sync group create acme
step "...the project" 0 -- hkm sync project create acme.clinic
step "...and the room" 0 -- hkm sync room create "$SCOPE"
step "a last-write-wins field" 0 -- hkm sync set visits v-1 patient "Ada Byron" --scope "$SCOPE"
step "a nested path becomes a nested object" 0 -- hkm sync set visits v-1 vitals.bp.systolic 128 --scope "$SCOPE"
step "...and another beside it" 0 -- hkm sync set visits v-1 vitals.bp.diastolic 82 --scope "$SCOPE"
step "a counter, which adds rather than replaces" 0 -- hkm sync inc visits v-1 seen 1 --scope "$SCOPE"
step "a set member" 0 -- hkm sync add visits v-1 tags fever --scope "$SCOPE"
step "...and another" 0 -- hkm sync add visits v-1 tags walk-in --scope "$SCOPE"
step "the merged document" 0 -- hkm sync get visits v-1 --scope "$SCOPE"
step "a bare word is a string; valid JSON is structured" 0 -- hkm sync set visits v-1 meta '{"a":[3,2,1],"b":1}' --scope "$SCOPE"
step "...which reads back as structure, not as text" 0 -- hkm sync get visits v-1 --scope "$SCOPE"
step "remove a set member" 0 -- hkm sync rm visits v-1 tags fever --scope "$SCOPE"
step "delete one field" 0 -- hkm sync del visits v-1 meta --scope "$SCOPE"
step "what is left" 0 -- hkm sync get visits v-1 --scope "$SCOPE"
step "every collection" 0 -- hkm sync ls --scope "$SCOPE"
step "every document in one" 0 -- hkm sync ls visits --scope "$SCOPE"
step "a document that does not exist is null, not an error" 0 -- hkm sync get visits nobody --scope "$SCOPE"
step "the history — nothing was overwritten" 0 -- hkm sync log --limit 12
step "...machine-readable, one op per line" 0 -- bash -c "'$HKM' sync log --dir '$REALM' --limit 3 --json"

# ══════════════════════════ 4. rooms and the directory ══════════════════════════
sec "Rooms, groups and the directory"

step "a second room in the same project" 0 -- hkm sync room create "$SCOPE2"
step "a document in it, so there is something to be refused later" 0 -- hkm sync set notes n-1 body "billing note" --scope "$SCOPE2"
step "what the directory declares" 0 -- hkm sync room ls
step "...and which scopes actually hold data" 0 -- hkm sync rooms
step "the directory is ordinary data: it is in the log like everything else" 0 -- hkm sync log --limit 4

# ══════════════════════════ 5. serving ══════════════════════════
sec "Serving it"

step "make a token nothing can guess" 0 -- bash -c "openssl rand -hex 32"
step "keep it in a file only this user can read" 0 -- bash -c "ls -l '$WORK/etc/realm.token'"
"$HKM" sync serve --dir "$REALM" --listen "127.0.0.1:$PORT" --socket "$SOCK" \
  --token "$TOKEN" --origin "https://app.example.test" > "$WORK/log/serve.log" 2>&1 &
SERVER_PID=$!
wait_for_port "$PORT" || exit 1
step "what the server says on start" 0 -- cat "$WORK/log/serve.log"
step "is it alive — the one endpoint a load balancer needs" 0 -- curl -s "http://127.0.0.1:$PORT/healthz"
step "who is connected" 0 -- hkm sync who "127.0.0.1:$PORT" --token "$TOKEN"
step "reading the served realm locally still works" 0 -- hkm sync get visits v-1 --scope "$SCOPE"
step "...but WRITING to it does not, and that refusal is the feature" 1 -- hkm sync set visits v-1 patient "somebody else" --scope "$SCOPE"

sec "Refusing to be insecure"

step "a public interface with no token at all" 1 -- "$HKM" sync serve --dir "$REALM" --listen "0.0.0.0:9899"
step "...with a short one" 1 -- "$HKM" sync serve --dir "$REALM" --listen "0.0.0.0:9899" --token "hunter2"
step "...with a strong token, but still no TLS in front of it" 1 -- "$HKM" sync serve --dir "$REALM" --listen "0.0.0.0:9899" --token "$TOKEN"

# ══════════════════════════ 6. a second device, and the merge ══════════════════════════
sec "Devices, and what happens when they disagree"

step "the clinic desktop clones the realm" 0 -- "$HKM" sync clone "127.0.0.1:$PORT" --dir "$CLINIC" --token "$TOKEN" --name clinic-desktop
step "a branch laptop does the same" 0 -- "$HKM" sync clone "127.0.0.1:$PORT" --dir "$BRANCH" --token "$TOKEN" --name branch-laptop
step "each adopted the realm id and minted an id of its own" 0 -- "$HKM" sync stat --dir "$BRANCH"
step "now they are apart. The clinic counts a patient" 0 -- "$HKM" sync inc visits v-1 seen 1 --dir "$CLINIC" --scope "$SCOPE"
step "...and the laptop counts one too" 0 -- "$HKM" sync inc visits v-1 seen 1 --dir "$BRANCH" --scope "$SCOPE"
step "the clinic writes a triage note" 0 -- "$HKM" sync set visits v-1 triage "seen at the clinic" --dir "$CLINIC" --scope "$SCOPE"
step "...and the laptop disagrees, later" 0 -- "$HKM" sync set visits v-1 triage "seen at home, referred" --dir "$BRANCH" --scope "$SCOPE"
step "two different answers, both legitimate" 0 -- "$HKM" sync get visits v-1 --dir "$CLINIC" --scope "$SCOPE"
step "...this is the laptop's" 0 -- "$HKM" sync get visits v-1 --dir "$BRANCH" --scope "$SCOPE"
step "the clinic syncs" 0 -- "$HKM" sync now "127.0.0.1:$PORT" --dir "$CLINIC" --token "$TOKEN" --name clinic-desktop
step "...then the laptop" 0 -- "$HKM" sync now "127.0.0.1:$PORT" --dir "$BRANCH" --token "$TOKEN" --name branch-laptop
step "...and the clinic once more, to collect what the laptop brought" 0 -- "$HKM" sync now "127.0.0.1:$PORT" --dir "$CLINIC" --token "$TOKEN" --name clinic-desktop
step "the laptop's answer" 0 -- "$HKM" sync get visits v-1 --dir "$BRANCH" --scope "$SCOPE"
step "the clinic's, byte for byte the same" 0 -- "$HKM" sync get visits v-1 --dir "$CLINIC" --scope "$SCOPE"
step "the server's, the same again" 0 -- hkm sync get visits v-1 --scope "$SCOPE"
step "the counter kept BOTH increments, and both triage values are in the log" 0 -- hkm sync log --since 14 --limit 10
step "every device the realm knows, and how far each has acknowledged" 0 -- hkm sync devices

# ══════════════════════════ 7. membership ══════════════════════════
sec "Who may enter a room"

step "who may enter, before anyone is granted" 0 -- hkm sync members "$SCOPE"
BRANCH_DEV="$(devid "$BRANCH")"
step "an admin grants the laptop editor on the room" 0 -- "$HKM" sync grant "$SCOPE" "$BRANCH_DEV" --role editor --dir "$CLINIC"
step "...and syncs the grant up, because a grant is just an op" 0 -- "$HKM" sync now "127.0.0.1:$PORT" --dir "$CLINIC" --token "$TOKEN" --name clinic-desktop
step "the server's member list now names it" 0 -- hkm sync members "$SCOPE"
step "take it away again" 0 -- "$HKM" sync revoke "$SCOPE" "$BRANCH_DEV" --dir "$CLINIC"
step "...and sync that up too" 0 -- "$HKM" sync now "127.0.0.1:$PORT" --dir "$CLINIC" --token "$TOKEN" --name clinic-desktop
step "revoked, and the grant is still in the history — the past is not rewritten" 0 -- hkm sync members "$SCOPE"



# ══════════════════════════ 8. TLS in front ══════════════════════════
sec "TLS, terminated in front of it"

step "a certificate — in production this comes from your CA; here it is self-signed" 0 -- \
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
    -subj "/CN=sync.example.test" -addext "subjectAltName=IP:127.0.0.1,DNS:sync.example.test" \
    -keyout "$WORK/etc/tls.key" -out "$WORK/etc/tls.crt"

cat > "$WORK/etc/nginx.conf" <<NGINX
# hkm sync behind nginx. TWO front doors, because the clients are not alike:
#   http{}   port $TLS_PORT — browsers and the SDKs: POST /sync and the WebSocket
#   stream{} port $TLS_LINE — the hkm CLI over https://, which is the LINE
#                             protocol inside TLS and not HTTP at all
worker_processes 1;
error_log $WORK/log/nginx-error.log warn;
pid        $WORK/run/nginx.pid;
events { worker_connections 256; }

http {
  access_log $WORK/log/nginx-access.log;
  client_body_temp_path $WORK/run/body;
  proxy_temp_path       $WORK/run/proxy;
  fastcgi_temp_path     $WORK/run/fastcgi;
  uwsgi_temp_path       $WORK/run/uwsgi;
  scgi_temp_path        $WORK/run/scgi;

  map \$http_upgrade \$connection_upgrade { default upgrade; '' close; }

  server {
    listen $TLS_PORT ssl;
    server_name sync.example.test;
    ssl_certificate     $WORK/etc/tls.crt;
    ssl_certificate_key $WORK/etc/tls.key;
    ssl_protocols TLSv1.2 TLSv1.3;

    location / {
      proxy_pass http://127.0.0.1:$PORT;
      proxy_http_version 1.1;                        # (1) a WebSocket needs 1.1
      proxy_set_header Upgrade \$http_upgrade;        # (2) and the upgrade pair
      proxy_set_header Connection \$connection_upgrade;
      proxy_set_header Host \$host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_buffering off;                           # (3) a long poll must not be buffered
      proxy_read_timeout 120s;                       #     and must outlive the 25s hold
      proxy_send_timeout 120s;
    }
  }
}

stream {
  server {
    listen $TLS_LINE ssl;
    ssl_certificate     $WORK/etc/tls.crt;
    ssl_certificate_key $WORK/etc/tls.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    proxy_pass 127.0.0.1:$PORT;                      # raw TCP, no HTTP anywhere
    proxy_timeout 120s;
  }
}
NGINX
mkdir -p "$WORK/run/body" "$WORK/run/proxy" "$WORK/run/fastcgi" "$WORK/run/uwsgi" "$WORK/run/scgi"

step "the whole nginx config — two doors, one server behind them" 0 -- cat "$WORK/etc/nginx.conf"
step "nginx checks it before you reload anything" 0 -- nginx -t -c "$WORK/etc/nginx.conf"
nginx -c "$WORK/etc/nginx.conf" 2>>"$WORK/log/nginx-start.log"
NGINX_CONF="$WORK/etc/nginx.conf"
wait_for_tls "$TLS_PORT" || exit 1

step "health, through TLS, over the HTTP door" 0 -- \
  bash -c "curl -s --cacert '$WORK/etc/tls.crt' 'https://127.0.0.1:$TLS_PORT/healthz'"
# Two protocol lines in one request body: the hello every HTTP request must
# carry, then the thing being asked. This is exactly what an SDK sends.
printf '{"t":"hello","device":"aaaaaaaaaaaaaaaa","name":"sdk-probe","token":"%s"}\n{"t":"ping"}\n' \
  "$TOKEN" > "$WORK/run/hello.ndjson"
step "an SDK's POST /sync, through the same door" 0 -- bash -c \
  "curl -s --cacert '$WORK/etc/tls.crt' -X POST --data-binary @'$WORK/run/hello.ndjson' 'https://127.0.0.1:$TLS_PORT/sync'"

step "the CLI pointed at the HTTP door — and the mistake it makes plain" 1 -- \
  "$HKM" sync who "https://127.0.0.1:$TLS_PORT" --dir "$BRANCH2" --token "$TOKEN" --name probe --tls-ca "$WORK/etc/tls.crt"
step "what nginx was actually asked for" 0 -- bash -c "tail -1 '$WORK/log/nginx-access.log'"

step "the CLI at the STREAM door, with no CA — refused, as it should be" 1 -- \
  "$HKM" sync who "https://127.0.0.1:$TLS_LINE" --dir "$BRANCH2" --token "$TOKEN" --name probe
step "...and with the CA it is told to trust" 0 -- \
  "$HKM" sync who "https://127.0.0.1:$TLS_LINE" --dir "$BRANCH2" --token "$TOKEN" --name probe --tls-ca "$WORK/etc/tls.crt"
step "a full two-way sync over TLS" 0 -- \
  "$HKM" sync now "https://127.0.0.1:$TLS_LINE" --dir "$BRANCH" --token "$TOKEN" --name branch-laptop --tls-ca "$WORK/etc/tls.crt"
step "a development shortcut, and it says what it costs" 0 -- \
  "$HKM" sync who "https://127.0.0.1:$TLS_LINE" --dir "$BRANCH2" --token "$TOKEN" --name probe --tls-insecure


# ══════════════════════════ 9. credentials ══════════════════════════
sec "Credentials, instead of one shared secret"

cred_secret() { sed 's/\x1b\[[0-9;]*m//g' | awk '$2=="secret"{print $3}'; }

step "issue one for a device, with an expiry" 0 -- "$HKM" sync cred issue nurse-phone --dir "$REALM" --expires-in 7d
PHONE_CRED="$("$HKM" sync cred issue nurse-phone-2 --dir "$REALM" --expires-in 7d 2>/dev/null | cred_secret)"
step "...and a read-only one for a screen that only displays" 0 -- \
  "$HKM" sync cred issue ward-display --dir "$REALM" --read-only --expires-in 30d
DISPLAY_CRED="$("$HKM" sync cred issue ward-display-2 --dir "$REALM" --read-only --expires-in 30d 2>/dev/null | cred_secret)"
step "what has been issued" 0 -- "$HKM" sync cred ls --dir "$REALM"
step "the phone clones with its OWN secret, never the realm token" 0 -- \
  "$HKM" sync clone "127.0.0.1:$PORT" --dir "$WORK/phone" --token "$PHONE_CRED" --name nurse-phone
step "it writes" 0 -- "$HKM" sync set visits v-2 patient "Grace Hopper" --dir "$WORK/phone" --scope "$SCOPE"
step "...and the credential is enough to push it" 0 -- \
  "$HKM" sync now "127.0.0.1:$PORT" --dir "$WORK/phone" --token "$PHONE_CRED" --name nurse-phone
step "the server has it" 0 -- hkm sync get visits v-2 --scope "$SCOPE"
step "the read-only credential reads the same document" 0 -- \
  "$HKM" sync clone "127.0.0.1:$PORT" --dir "$WORK/display" --token "$DISPLAY_CRED" --name ward-display
step "...and what it pulled is all there" 0 -- "$HKM" sync get visits v-2 --dir "$WORK/display" --scope "$SCOPE"
step "a write of its own is accepted locally — the refusal happens at the server" 0 -- \
  "$HKM" sync set visits v-2 patient "nobody" --dir "$WORK/display" --scope "$SCOPE"
step "...and there it is refused" 1 -- \
  "$HKM" sync push "127.0.0.1:$PORT" --dir "$WORK/display" --token "$DISPLAY_CRED" --name ward-display
step "the server never took it" 0 -- hkm sync get visits v-2 --scope "$SCOPE"
step "a credential may push only the ops its OWN device wrote" 1 -- \
  "$HKM" sync push "127.0.0.1:$PORT" --dir "$BRANCH" --token "$PHONE_CRED" --name nurse-phone
step "push the expiry out, without changing the secret" 0 -- \
  "$HKM" sync cred renew nurse-phone-2 --dir "$REALM" --expires-in 90d
step "a NEW secret for the same id — what you do after a leak" 0 -- \
  "$HKM" sync cred rotate nurse-phone-2 --dir "$REALM"
step "the old secret stops working at once, on the server already running" 1 -- \
  "$HKM" sync who "127.0.0.1:$PORT" --dir "$WORK/phone" --token "$PHONE_CRED"
step "revoke it entirely" 0 -- "$HKM" sync cred revoke nurse-phone-2 --dir "$REALM"
step "a revoked id is never reissued" 1 -- "$HKM" sync cred issue nurse-phone-2 --dir "$REALM"
step "what is left" 0 -- "$HKM" sync cred ls --dir "$REALM"

# ══════════════════════════ 10. scoped tokens ══════════════════════════
sec "A token that reaches one room only"

stop_server
start_server --token "$TOKEN" --partition-token "$SCOPE:triage-only-secret" || exit 1
step "the server now also holds a token for one room" 0 -- cat "$WORK/log/serve.log"
step "a triage device clones with that token, and nothing else" 0 -- \
  "$HKM" sync clone "127.0.0.1:$PORT" --dir "$WORK/triage" --token "triage-only-secret" --name triage-tablet
step "it has the triage room" 0 -- "$HKM" sync get visits v-1 --dir "$WORK/triage" --scope "$SCOPE"
step "...and nothing at all of the other one" 0 -- "$HKM" sync get notes n-1 --dir "$WORK/triage" --scope "$SCOPE2"
# Asked at the protocol, because that is where the ceiling is enforced: two
# lines, the hello and a pull naming a room this token was never given.
printf '{"t":"hello","device":"bbbbbbbbbbbbbbbb","name":"triage-tablet","token":"triage-only-secret"}\n{"t":"pull","since":0,"limit":10,"partition":"%s","deep":true}\n' \
  "$SCOPE2" > "$WORK/run/outofscope.ndjson"
step "asking for the other room by name is refused outright" 0 -- bash -c \
  "curl -s -X POST --data-binary @'$WORK/run/outofscope.ndjson' 'http://127.0.0.1:$PORT/sync'"
# ...and the same request for its OWN room, so the refusal above is the scope
# and not the shape of the request.
printf '{"t":"hello","device":"bbbbbbbbbbbbbbbb","name":"triage-tablet","token":"triage-only-secret"}\n{"t":"pull","since":0,"limit":2,"partition":"%s","deep":true}\n' \
  "$SCOPE" > "$WORK/run/inscope.ndjson"
step "...while its own room answers normally" 0 -- bash -c \
  "curl -s -X POST --data-binary @'$WORK/run/inscope.ndjson' 'http://127.0.0.1:$PORT/sync' | cut -c1-120"
step "its own room syncs as often as it likes" 0 -- \
  "$HKM" sync now "127.0.0.1:$PORT" --dir "$WORK/triage" --token "triage-only-secret" --name triage-tablet --scope "$SCOPE"
step "...and it cannot open a consumer group, which would pin the whole log" 1 -- \
  "$HKM" sync consume "127.0.0.1:$PORT" --dir "$WORK/triage" --token "triage-only-secret" --group billing --limit 2

# ══════════════════════════ 11. membership enforced ══════════════════════════
sec "Requiring membership"

stop_server
start_server --token "$TOKEN" --require-membership || exit 1
step "the banner says the rule is on" 0 -- cat "$WORK/log/serve.log"
step "the realm token is the operator's own key and skips the check" 0 -- \
  "$HKM" sync who "127.0.0.1:$PORT" --token "$TOKEN" --dir "$BRANCH2" --name operator
STRANGER="$("$HKM" sync cred issue stranger --dir "$REALM" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | awk '/secret/ {print $NF}')"
step "a credential for a device nobody granted" 0 -- "$HKM" sync cred ls --dir "$REALM"
step "it is refused the room" 1 -- \
  "$HKM" sync pull "127.0.0.1:$PORT" --dir "$WORK/stranger" --token "$STRANGER" --name stranger --scope "$SCOPE"

# ══════════════════════════ 12. encryption at rest ══════════════════════════
sec "Encryption at rest"

stop_server
step "before: the patient's name is readable in the file" 0 -- \
  bash -c "strings '$REALM/oplog.hkml' | grep -c 'Ada Byron' && strings '$REALM/oplog.hkml' | grep -m1 'Ada Byron'"
step "generate a key" 0 -- "$HKM" sync key new "$WORK/etc/realm.key"
step "encrypt the realm in place" 0 -- "$HKM" sync key set --dir "$REALM" --key-file "$WORK/etc/realm.key"
step "after: it is not there any more" 1 -- bash -c "strings '$REALM/oplog.hkml' | grep -c 'Ada Byron'"
step "is this realm encrypted, and does my key open it" 0 -- "$HKM" sync key show --dir "$REALM" --key-file "$WORK/etc/realm.key"
step "every command needs the key now, including a read" 1 -- "$HKM" sync get visits v-1 --dir "$REALM" --scope "$SCOPE"
step "...with it, nothing changed" 0 -- "$HKM" sync get visits v-1 --dir "$REALM" --key-file "$WORK/etc/realm.key" --scope "$SCOPE"
step "name the key once, the way a service unit does" 0 -- \
  env HKM_SYNC_KEY_FILE="$WORK/etc/realm.key" "$HKM" sync stat --dir "$REALM"
step "rotate to a second key" 0 -- bash -c "'$HKM' sync key new '$WORK/etc/realm2.key' >/dev/null && '$HKM' sync key rotate --dir '$REALM' --key-file '$WORK/etc/realm.key' --new-key-file '$WORK/etc/realm2.key'"
step "the OLD key no longer opens it" 1 -- "$HKM" sync key show --dir "$REALM" --key-file "$WORK/etc/realm.key"
step "the new one does" 0 -- "$HKM" sync key show --dir "$REALM" --key-file "$WORK/etc/realm2.key"
step "remove encryption again, and the data survived the round trip" 0 -- \
  bash -c "'$HKM' sync key clear --dir '$REALM' --key-file '$WORK/etc/realm2.key' --yes && '$HKM' sync get visits v-1 --dir '$REALM' --scope '$SCOPE'"

# ══════════════════════════ 13. consumer groups ══════════════════════════
sec "Durable streams: reading the log at your own pace"

start_server --token "$TOKEN" || exit 1
# --limit is the PAGE size, not a cap: with no --follow the command keeps
# asking until the server says there is no more, so one run drains the log.
step "a billing job reads the log as a named group — the first records it is handed" 0 -- bash -c \
  "'$HKM' sync consume '127.0.0.1:$PORT' --dir '$CLINIC' --token '$TOKEN' --group billing --limit 5 | head -3"
step "...and the run before it committed where it stopped, so this one has nothing to do" 0 -- \
  "$HKM" sync consume "127.0.0.1:$PORT" --dir "$CLINIC" --token "$TOKEN" --group billing --limit 5
step "every group, its offset, and how far behind it is" 0 -- hkm sync consumers
step "replay from the beginning — the same records again, on purpose" 0 -- bash -c \
  "'$HKM' sync consume '127.0.0.1:$PORT' --dir '$CLINIC' --token '$TOKEN' --group billing --from 0 --limit 500 | tail -5"
step "the committed offset did not move backwards" 0 -- hkm sync consumers

# ══════════════════════════ 14. backup ══════════════════════════
sec "Backing it up while it is running"

step "a hot copy, with the server still serving" 0 -- "$HKM" sync backup "$WORK/backup" --dir "$REALM"
step "the copy is a realm of its own, and it checks out" 0 -- "$HKM" sync verify --dir "$WORK/backup"
step "same realm id, so a restore is a restore and not a fork" 0 -- "$HKM" sync stat --dir "$WORK/backup"
step "a destination that already holds a realm is refused" 1 -- "$HKM" sync backup "$WORK/backup" --dir "$REALM"
step "...and the backup carries the credentials, so devices keep working" 0 -- bash -c "ls '$WORK/backup'"

# ══════════════════════════ 15. verify and repair ══════════════════════════
sec "When the disk lies: verify, and repair"

stop_server
step "every checksum and the whole hash chain" 0 -- hkm sync verify
cp -R "$WORK/backup" "$WORK/damaged"
rm -f "$WORK/damaged/lock"
DSIZE="$(wc -c < "$WORK/damaged/oplog.hkml" | tr -d ' ')"
step "now corrupt a byte in the middle of a copy, the way bad hardware would" 0 -- bash -c \
  "printf 'X' | dd of='$WORK/damaged/oplog.hkml' bs=1 seek=$((DSIZE/2)) conv=notrunc 2>/dev/null; echo 'one byte changed at offset '$((DSIZE/2))"
step "verify finds it, and says where" 1 -- "$HKM" sync verify --dir "$WORK/damaged"
step "repair truncates to the last good op — and says what that costs" 0 -- \
  "$HKM" sync verify --repair --dir "$WORK/damaged"
step "what survived" 0 -- "$HKM" sync stat --dir "$WORK/damaged"
step "...and it verifies clean now" 0 -- "$HKM" sync verify --dir "$WORK/damaged"
step "which is why the backup, not the repair, is the recovery plan" 0 -- "$HKM" sync stat --dir "$WORK/backup"

# ══════════════════════════ 16. retention ══════════════════════════
sec "Retention: what the log keeps, and what lets it go"

# Everything that has acknowledged nothing — a probe that connected once and
# never came back. The self row is excluded: this replica wrote those ops, so
# it is fully acknowledged by definition.
cat > "$WORK/bin/never-acked" <<'SCRIPT'
#!/bin/bash
# Every device that has acknowledged nothing, which is every device holding the
# prune horizon at zero. The "this replica" row is excluded: it authored those
# ops, so it has them all by definition.
hkm sync devices | sed 's/\x1b\[[0-9;]*m//g' \
  | awk -F'│' 'NF>6 { id=$3; name=$4; ack=$6
                      gsub(/ /,"",id); gsub(/ /,"",ack); gsub(/^ +| +$/,"",name)
                      if (ack=="0" && name!="this replica" && id ~ /^[0-9a-f]{16}$/) print id }'
SCRIPT
chmod +x "$WORK/bin/never-acked"
never_acked() { "$WORK/bin/never-acked"; }

step "the size, the cursor and the prune horizon" 0 -- hkm sync stat
step "every device, and how far each has acknowledged" 0 -- hkm sync devices
step "a rewrite that keeps every op — defragmentation, not deletion" 0 -- hkm sync compact
step "nothing is reclaimed: the horizon is zero, because something acknowledged nothing" 0 -- hkm sync compact --prune --keep 0
step "the script that lists them" 0 -- cat "$WORK/bin/never-acked"
step "...and what it finds: probes that connected once" 0 -- never-acked
FIRST_DEAD="$(never_acked | head -1)"
step "release the first one's hold" 0 -- "$HKM" sync forget "$FIRST_DEAD" --dir "$REALM"
for d in $(never_acked); do "$HKM" sync forget "$d" --dir "$REALM" >/dev/null 2>&1; done
step "...and the rest of them the same way; the rows stay, marked, and hold nothing" 0 -- hkm sync devices
step "the consumer group holds the log too, by design" 0 -- hkm sync consumers
step "release that as well" 0 -- hkm sync retire billing
step "now the horizon is the end of the log, and the prune reclaims" 0 -- hkm sync compact --prune --keep 0
step "fewer ops, fewer bytes" 0 -- hkm sync stat
step "...and every document is exactly what it was" 0 -- hkm sync get visits v-1 --scope "$SCOPE"
step "...including the second one" 0 -- hkm sync get visits v-2 --scope "$SCOPE"
step "...and the history that is left still verifies" 0 -- hkm sync verify
step "retiring a group that does not exist changes nothing" 0 -- hkm sync retire no-such-group

# ══════════════════════════ 17. monitoring ══════════════════════════
sec "Monitoring"

start_server --token "$TOKEN" --idle 900 --max-log-mb 512 || exit 1
step "the banner states the ceilings it is running under" 0 -- cat "$WORK/log/serve.log"
step "the health endpoint: no token, no state, cheap enough for every few seconds" 0 -- \
  bash -c "curl -s -i 'http://127.0.0.1:$PORT/healthz' | head -4"
step "the numbers worth graphing" 0 -- hkm sync stat
step "who is connected, and on which transport" 0 -- hkm sync who "127.0.0.1:$PORT" --token "$TOKEN"
step "an unknown path is a plain 404, not a stack trace" 0 -- \
  bash -c "curl -s -o /dev/null -w '%{http_code}\n' 'http://127.0.0.1:$PORT/admin'"
step "a request with no token is refused at the handshake" 0 -- bash -c \
  "printf '{\"t\":\"hello\",\"device\":\"cccccccccccccccc\",\"name\":\"probe\"}\n' | curl -s -X POST --data-binary @- 'http://127.0.0.1:$PORT/sync'"

# ══════════════════════════ 18. as a service ══════════════════════════
sec "Running it as a service"

cat > "$WORK/etc/hkm-sync.service" <<UNIT
[Unit]
Description=hkm sync realm
After=network-online.target

[Service]
Type=simple
User=hkm
Group=hkm
WorkingDirectory=/var/lib/hkm
Environment=HKM_SYNC_DIR=/var/lib/hkm/realm
Environment=HKM_SYNC_KEY_FILE=/etc/hkm/realm.key
EnvironmentFile=/etc/hkm/sync.env
ExecStart=/usr/local/bin/hkm sync serve --listen 127.0.0.1:9777 --idle 900 --max-log-mb 512
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=/var/lib/hkm
StateDirectory=hkm

[Install]
WantedBy=multi-user.target
UNIT
printf 'HKM_SYNC_TOKEN=%s\n' "$TOKEN" > "$WORK/etc/sync.env"
chmod 600 "$WORK/etc/sync.env"
step "a systemd unit — the token comes from a file, never from the command line" 0 -- \
  cat "$WORK/etc/hkm-sync.service"
step "...and that file, readable by nobody else" 0 -- bash -c "ls -l '$WORK/etc/sync.env'; cat '$WORK/etc/sync.env' | sed 's/=.*/=<the token>/'"
cat > "$WORK/etc/com.alfacode.hkm-sync.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>              <string>com.alfacode.hkm-sync</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/local/bin/hkm</string>
    <string>sync</string><string>serve</string>
    <string>--listen</string><string>127.0.0.1:9777</string>
    <string>--idle</string><string>900</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HKM_SYNC_DIR</key>      <string>/usr/local/var/hkm/realm</string>
    <key>HKM_SYNC_KEY_FILE</key> <string>/usr/local/etc/hkm/realm.key</string>
  </dict>
  <key>RunAtLoad</key>           <true/>
  <key>KeepAlive</key>           <true/>
  <key>StandardOutPath</key>     <string>/usr/local/var/log/hkm-sync.log</string>
  <key>StandardErrorPath</key>   <string>/usr/local/var/log/hkm-sync.log</string>
</dict>
</plist>
PLIST
step "the macOS equivalent" 0 -- cat "$WORK/etc/com.alfacode.hkm-sync.plist"
step "...and it is well-formed, which launchd will not tell you" 0 -- \
  plutil -lint "$WORK/etc/com.alfacode.hkm-sync.plist"

# ══════════════════════════ 19. the checklist ══════════════════════════
sec "Before you call it production"

step "the realm verifies" 0 -- hkm sync verify
step "it is encrypted at rest, or you decided it need not be" 0 -- "$HKM" sync key show --dir "$REALM"
step "it listens on loopback only" 0 -- bash -c "grep -i listen '$WORK/log/serve.log' | head -2"
step "the backup exists, and it verifies too" 0 -- "$HKM" sync verify --dir "$WORK/backup"
step "every credential has an expiry" 0 -- "$HKM" sync cred ls --dir "$REALM"
step "nothing is behind, and nothing is holding the log" 0 -- hkm sync consumers
step "the version you are shipping" 0 -- "$HKM" --version

echo "manual mismatches: $FAILED"
