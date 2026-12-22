#!/bin/bash
# The three "hello world" runs, one per language, against one fresh realm.
#
# Each is the example file checked in beside its SDK, run verbatim: the report
# prints the file and this transcript side by side, so nothing in the PDF is
# re-typed. All three write into the same realm, which is the point of the last
# step — three languages, one document store, no schema anywhere.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS="$(cd "$HERE/../.." && pwd)"
WORK="${HKMTUT_DIR:-$HERE/work}"
export CAP="$WORK/qs"
rm -rf "$WORK/qs" "$WORK/qsrealm" "$WORK/qs-js" "$WORK/qs-php" "$WORK/qs-kt"
source "$HERE/../sync-feature/harness.sh"

HKM="${HKM:-$TOOLS/zig-out/bin/hkm}"
KT="${KT:-$TOOLS/sdk/kotlin/sync-demo/build/install/sync-demo/bin/sync-demo}"
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home}"
PORT="${QS_PORT:-9815}"
TOKEN="quickstart-secret"
SCOPE="clinic.outreach.kampala"
WS="ws://127.0.0.1:$PORT/"
HTTP="http://127.0.0.1:$PORT/sync"

cleanup() { [ -n "${HUB_PID:-}" ] && kill "$HUB_PID" 2>/dev/null; wait 2>/dev/null; return 0; }
trap cleanup EXIT

sec "One realm for all three"
step "create the realm" 0 -- "$HKM" sync init --dir "$WORK/qsrealm" --name quickstart
step "declare the group" 0 -- "$HKM" sync group create clinic --dir "$WORK/qsrealm"
step "declare the project" 0 -- "$HKM" sync project create clinic.outreach --dir "$WORK/qsrealm"
step "declare the room" 0 -- "$HKM" sync room create "$SCOPE" --dir "$WORK/qsrealm"
"$HKM" sync serve --dir "$WORK/qsrealm" --listen "127.0.0.1:$PORT" --token "$TOKEN" > "$WORK/qs.log" 2>&1 &
HUB_PID=$!
for _ in $(seq 1 60); do curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && break; sleep 0.2; done
step "serve it" 0 -- cat "$WORK/qs.log"

sec "JavaScript"
step "node examples/quickstart.mjs" 0 -- node "$TOOLS/sdk/js/examples/quickstart.mjs" "$WS" "$TOKEN" "$WORK/qs-js"

sec "PHP"
step "php examples/quickstart.php" 0 -- php "$TOOLS/sdk/php/examples/quickstart.php" "$HTTP" "$TOKEN" "$WORK/qs-php"

sec "Android / Kotlin"
step "the same flow from the Kotlin SDK" 0 -- "$KT" --dir "$WORK/qs-kt" --endpoint "$WS" \
  --token "$TOKEN" --name ward-phone --scope "$SCOPE" quickstart

sec "One realm, three languages"
step "every document in the room" 0 -- "$HKM" sync ls visits --dir "$WORK/qsrealm" --scope "$SCOPE"
step "the JS replica's document, read by the engine" 0 -- "$HKM" sync get visits v-2001 --dir "$WORK/qsrealm" --scope "$SCOPE"
step "the PHP replica's" 0 -- "$HKM" sync get visits v-2002 --dir "$WORK/qsrealm" --scope "$SCOPE"
step "the Kotlin replica's" 0 -- "$HKM" sync get visits v-2003 --dir "$WORK/qsrealm" --scope "$SCOPE"
step "and the log that holds every one of them" 0 -- "$HKM" sync stat --dir "$WORK/qsrealm"

echo "quickstart mismatches: $FAILED"
