#!/bin/bash
# Four devices on one realm — three online, one in the field with no signal.
#
# Every step is run for real: a hub serving on a real port, a browser replica in
# headless Chrome, a PHP service over the HTTP bridge, and two Kotlin replicas
# (the module an Android app embeds) — one over a WebSocket, one over a link
# that goes down and comes back. The transcript is what the tutorial PDF prints.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${HKMTUT_DIR:-$HERE/work}"
rm -rf "$WORK"
mkdir -p "$WORK/shots"
source "$HERE/lib.sh"
make_devices
trap stop_all EXIT
echo "work: $WORK"

# ─────────────────────────────── the realm ──────────────────────────────────
sec "Starting the realm"

step "create the realm" 0 -- hub init --name outreach
step "declare the group" 0 -- hub group create clinic
step "declare the project" 0 -- hub project create clinic.outreach
step "declare the Kampala room" 0 -- hub room create "$ROOM"
step "declare the Gulu room" 0 -- hub room create "$ROOM2"
step "what the directory holds" 0 -- hub room ls

"$HKM" sync serve --dir "$WORK/hub" --listen "127.0.0.1:$PORT" --token "$TOKEN" \
  --origin "http://localhost:$STATIC_PORT" > "$WORK/hub.log" 2>&1 &
HUB_PID=$!
wait_for_port "$PORT" || exit 1
step "the hub is serving" 0 -- cat "$WORK/hub.log"

node "$HERE/link.mjs" "$LINK_PORT" "$PORT" > "$WORK/link.log" 2>&1 &
LINK_PID=$!
sleep 1
step "the field tablet's link is up" 0 -- cat "$WORK/link.log"

( cd "$TOOLS/sdk/js" && exec python3 -m http.server "$STATIC_PORT" --bind 127.0.0.1 ) > "$WORK/static.log" 2>&1 &
STATIC_PID=$!

# A browser already listening on the debug port would be driven instead of this
# one — with another profile, another replica and another realm. The first run
# of this script spent a screenshot proving it: the page came up `halted` on
# realm_mismatch, holding a replica from a different hub.
pkill -f "remote-debugging-port=$CDP_PORT" 2>/dev/null
sleep 1
"${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}" --headless=new --disable-gpu \
  --hide-scrollbars --remote-debugging-port="$CDP_PORT" --user-data-dir="$WORK/web" \
  --no-first-run --no-default-browser-check --remote-allow-origins='*' about:blank > "$WORK/chrome.log" 2>&1 &
CHROME_PID=$!
for _ in $(seq 1 40); do curl -fsS "http://127.0.0.1:$CDP_PORT/json/version" >/dev/null 2>&1 && break; sleep 0.25; done

# ───────────────────────────── the four devices ─────────────────────────────
sec "The four devices"

step "the PHP service opens its replica" 0 -- api info
step "the nurse's phone opens its replica" 0 -- nurse info
step "the field tablet opens its replica" 0 -- tablet info
step "the browser opens its replica" 0 -- web 01-connected "" 'window.client && window.client.getStatus()==="open"' 2500

# ─────────────────────────── writes from everywhere ─────────────────────────
sec "Each device writes"

step "the nurse records a patient" 0 -- nurse set visits v-1001 patient "str:Ada Byron"
step "...the vitals, as nested fields" 0 -- nurse set visits v-1001 vitals.bp.systolic int:128
step "...a tag" 0 -- nurse add visits v-1001 tags "str:fever"
step "...and one patient seen" 0 -- nurse inc visits v-1001 seen int:1
step "nothing has left the phone yet" 0 -- nurse info
step "the local document is already complete" 0 -- nurse get visits v-1001
step "a two-way sync sends them" 0 -- nurse sync

step "the PHP service pulls what it missed" 0 -- api pull
step "...and sees the whole document" 0 -- api get visits v-1001
step "the PHP service adds the fee" 0 -- api set visits v-1001 fee float:12.5
step "...and pushes, one way" 0 -- api push

step "the browser has it already — no poll, no refresh" 0 -- web 02-live "" 'window.client && window.client.docSnapshot("visits","v-1001").data?.fee===12.5' 2000

step "who is connected, and on what transport" 0 -- hub who "$HUB_HTTP" --token "$TOKEN"
step "every device the realm knows" 0 -- hub devices


# ──────────────────────── the tablet loses its signal ───────────────────────
sec "The fourth device goes into the field"

kill "$LINK_PID" 2>/dev/null; LINK_PID=""
sleep 0.5
step "the tablet tries to sync, and cannot" 1 -- tablet sync
step "so it writes locally instead" 0 -- tablet set visits v-1002 patient "str:Grace Hopper"
step "...one patient seen" 0 -- tablet inc visits v-1002 seen int:1
step "...and another" 0 -- tablet inc visits v-1002 seen int:1
step "...and a tag" 0 -- tablet add visits v-1002 tags "str:home-visit"
step "four writes queued, none lost" 0 -- tablet info
step "the tablet's own view is already complete" 0 -- tablet get visits v-1002

# ───────────────── meanwhile, the other three keep working ──────────────────
sec "While it is away"

step "the nurse triages v-1001 at 09:40" 0 -- nurse set visits v-1001 triage "str:seen at the clinic"
step "...and counts a patient" 0 -- nurse inc visits v-1001 seen int:1
step "the nurse syncs" 0 -- nurse sync
step "the PHP service takes a tag off" 0 -- api rm visits v-1001 tags "str:fever"
step "...and syncs" 0 -- api sync
step "the hub's v-1001" 0 -- hub get visits v-1001 --scope "$ROOM"
step "the browser, live, already shows it" 0 -- web 03-before-merge "" 'window.client && window.client.docSnapshot("visits","v-1001").data?.triage==="seen at the clinic"' 2000

# ──────────────── and the field tablet keeps working too ────────────────────
sec "The field has newer information"

step "at 09:50, still with no signal, the tablet re-triages" 0 -- tablet set visits v-1001 triage "str:seen at home, referred"
step "...and counts its own patient" 0 -- tablet inc visits v-1001 seen int:1
step "six writes queued now" 0 -- tablet info
step "the tablet shows its own answer" 0 -- tablet get visits v-1001

# ───────────────────────────── the tablet returns ───────────────────────────
sec "The tablet comes back"

node "$HERE/link.mjs" "$LINK_PORT" "$PORT" > "$WORK/link.log" 2>&1 &
LINK_PID=$!
sleep 1
step "the link is back" 0 -- cat "$WORK/link.log"
step "one sync, both directions" 0 -- tablet sync
step "nothing is queued" 0 -- tablet info
step "the tablet's new record reached the hub" 0 -- hub get visits v-1002 --scope "$ROOM"

sec "What the merge decided"

step "the hub's v-1001" 0 -- hub get visits v-1001 --scope "$ROOM"
step "the PHP service, after one pull" 0 -- api pull
step "...agrees, byte for byte" 0 -- api get visits v-1001
step "the nurse's phone, after one pull" 0 -- nurse pull
step "...agrees too" 0 -- nurse get visits v-1001
step "the tablet agrees" 0 -- tablet get visits v-1001
step "and the browser, with no reload" 0 -- web 04-merged "" 'window.client && window.client.docSnapshot("visits","v-1001").data?.seen===3n' 2000
step "the realm's own directory is ordinary data" 0 -- hub log --limit 8
step "both triage values are still in the log" 0 -- hub log --since 32

echo "mismatches: $FAILED"

# ───────────────────────────── the live channel ─────────────────────────────
sec "Staying live without polling"

# A worker loop holding one pull open. The server answers the moment a write
# lands, so this costs one request per change and nothing while it is quiet.
( api watch 8 > "$WORK/watch.out" 2>&1 ) &
WATCH_PID=$!
sleep 1
step "the nurse writes while the worker waits" 0 -- nurse set visits v-1003 patient "str:Katherine Johnson"
step "...and again" 0 -- nurse inc visits v-1003 seen int:1
step "the nurse syncs" 0 -- nurse sync
wait "$WATCH_PID" 2>/dev/null
step "what the PHP worker saw, with no polling interval" 0 -- cat "$WORK/watch.out"

# `sync watch` writes what it receives, so it needs a replica of its own.
"$HKM" sync clone "$HUB_HTTP" --dir "$WORK/watcher" --token "$TOKEN" --name watcher > "$WORK/watcher.log" 2>&1
step "the engine's own client does the same" 0 -- timeout 6 "$HKM" sync watch "$HUB_HTTP" --token "$TOKEN" --dir "$WORK/watcher" --wait 1500

# ────────────────────── device to device, with no hub ───────────────────────
sec "Two devices, no hub"

step "a supervisor's laptop clones the realm" 0 -- "$HKM" sync clone "$HUB_HTTP" --dir "$WORK/laptop" --token "$TOKEN" --name supervisor-laptop
"$HKM" sync serve --dir "$WORK/laptop" --listen "127.0.0.1:9814" --token "$TOKEN" > "$WORK/laptop.log" 2>&1 &
LAPTOP_PID=$!
wait_for_port 9814 || exit 1
step "the laptop serves the same realm" 0 -- cat "$WORK/laptop.log"

step "the nurse writes in a village with no uplink" 0 -- nurse set visits v-1004 patient "str:Mary Jackson"
step "...and syncs with the LAPTOP, not the hub" 0 -- "$KT" --dir "$WORK/nurse" --endpoint "ws://127.0.0.1:9814/" --token "$TOKEN" --name nurse-phone --scope "$ROOM" sync
step "the laptop has it" 0 -- "$HKM" sync get visits v-1004 --dir "$WORK/laptop" --scope "$ROOM"
step "the hub does not" 0 -- hub get visits v-1004 --scope "$ROOM"
# One writer per realm: `sync now` wants the laptop's log for itself, and the
# laptop's own server still holds it. Closing the server is the whole ceremony.
step "the laptop cannot sync up while it is still serving" 1 -- "$HKM" sync now "$HUB_HTTP" --dir "$WORK/laptop" --token "$TOKEN" --name supervisor-laptop
kill "$LAPTOP_PID" 2>/dev/null; wait "$LAPTOP_PID" 2>/dev/null; LAPTOP_PID=""
step "the supervisor closes the laptop's server, then syncs up" 0 -- "$HKM" sync now "$HUB_HTTP" --dir "$WORK/laptop" --token "$TOKEN" --name supervisor-laptop
step "...and now the hub does" 0 -- hub get visits v-1004 --scope "$ROOM"

# ─────────────────────── one tenant, one secret ─────────────────────────────
sec "A token that reaches one room only"

kill "$HUB_PID" 2>/dev/null
wait "$HUB_PID" 2>/dev/null
"$HKM" sync serve --dir "$WORK/hub" --listen "127.0.0.1:$PORT" --token "$TOKEN" \
  --origin "http://localhost:$STATIC_PORT" \
  --partition-token "$ROOM2:gulu-only-secret" > "$WORK/hub2.log" 2>&1 &
HUB_PID=$!
wait_for_port "$PORT" || exit 1
step "the hub restarts with a room token" 0 -- cat "$WORK/hub2.log"

step "a Gulu device writes in its own room" 0 -- "$PHP_BIN" "$PHP_DEVICE" --dir "$WORK/gulu" --endpoint "$HUB_HTTP" --token "gulu-only-secret" --name gulu-clinic --scope "$ROOM2" set visits g-1 patient "str:Chinua Achebe"
step "...and syncs" 0 -- "$PHP_BIN" "$PHP_DEVICE" --dir "$WORK/gulu" --endpoint "$HUB_HTTP" --token "gulu-only-secret" --name gulu-clinic --scope "$ROOM2" sync
step "it cannot reach Kampala's room" 1 -- "$PHP_BIN" "$PHP_DEVICE" --dir "$WORK/gulu2" --endpoint "$HUB_HTTP" --token "gulu-only-secret" --name gulu-clinic --scope "$ROOM" pull
step "the hub holds both rooms" 0 -- hub rooms

step "the browser lost its socket and came back" 0 -- web 05-reconnected "" 'window.client && window.client.getStatus()==="open"' 2500

# ─────────────────────────── a durable stream ───────────────────────────────
sec "A pipeline reading the log at its own pace"

step "a billing worker consumes the log" 0 -- hub consume "$HUB_HTTP" --token "$TOKEN" --group billing --limit 5
step "every group, its offset and its lag" 0 -- hub consumers
step "it reads the next page" 0 -- hub consume "$HUB_HTTP" --token "$TOKEN" --group billing --limit 5
step "the group's position is stored in the realm" 0 -- hub consumers

# ───────────────────── a resend is not a second write ───────────────────────
sec "Sending the same op twice"

step "the PHP service re-offers everything it ever wrote" 0 -- bash -c "cd '$WORK' && php -r '
require \"$TOOLS/sdk/php/src/autoload.php\";
use AlfacodeTeam\\HkmSync\\Realm;
\$r = Realm::open(\"$HUB_HTTP\", \"$WORK/api\", \"$TOKEN\", \"clinic-api\", \"$ROOM\");
echo \$r->resendOwn()->summary(), PHP_EOL;'"
step "the document did not change" 0 -- hub get visits v-1001 --scope "$ROOM"
step "and the log did not grow" 0 -- hub stat

echo "mismatches: $FAILED"
