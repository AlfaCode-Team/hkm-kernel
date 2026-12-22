#!/bin/bash
# Paths, the four devices, and the capture harness (reused from ../sync-feature).
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS="$(cd "$HERE/../.." && pwd)"

HKM="${HKM:-$TOOLS/zig-out/bin/hkm}"
PHP_BIN="${PHP_BIN:-php}"
PHP_DEVICE="$TOOLS/sdk/php/examples/device.php"
KT="${KT:-$TOOLS/sdk/kotlin/sync-demo/build/install/sync-demo/bin/sync-demo}"
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home}"

WORK="${HKMTUT_DIR:-$HERE/work}"
CAP="${CAP:-$WORK/cap}"
PORT="${PORT:-9811}"
LINK_PORT="${LINK_PORT:-9812}"
STATIC_PORT="${STATIC_PORT:-8080}"
export CDP_PORT="${CDP_PORT:-9222}"

HUB_WS="ws://127.0.0.1:$PORT/"
HUB_HTTP="http://127.0.0.1:$PORT/sync"
FIELD_HTTP="http://127.0.0.1:$LINK_PORT/sync"   # the tablet's link, which can go down
TOKEN="${TOKEN:-outreach-hub-secret}"
ROOM="clinic.outreach.kampala"
ROOM2="clinic.outreach.gulu"

# shellcheck source=../sync-feature/harness.sh
source "$HERE/../sync-feature/harness.sh"

# ── the four devices ────────────────────────────────────────────────────────
#
# Each is a one-line wrapper written into $WORK/bin, so a step in the transcript
# reads as the device that ran it — `nurse set visits v-1001 patient ...` — and
# so every command is a real executable the capture harness can run under a pty.
make_devices() {
  mkdir -p "$WORK/bin"
  cat > "$WORK/bin/hub" <<EOF
#!/bin/bash
exec "$HKM" sync "\$@" --dir "$WORK/hub"
EOF
  cat > "$WORK/bin/api" <<EOF
#!/bin/bash
exec "$PHP_BIN" "$PHP_DEVICE" --dir "$WORK/api" --endpoint "$HUB_HTTP" \
  --token "$TOKEN" --name clinic-api --scope "$ROOM" "\$@"
EOF
  cat > "$WORK/bin/nurse" <<EOF
#!/bin/bash
exec "$KT" --dir "$WORK/nurse" --endpoint "$HUB_WS" \
  --token "$TOKEN" --name nurse-phone --scope "$ROOM" "\$@"
EOF
  cat > "$WORK/bin/tablet" <<EOF
#!/bin/bash
exec "$KT" --dir "$WORK/tablet" --endpoint "$FIELD_HTTP" \
  --token "$TOKEN" --name field-tablet --scope "$ROOM" "\$@"
EOF
  chmod +x "$WORK/bin/"*
  PATH="$WORK/bin:$PATH"
  export PATH
}

# The browser device is driven over CDP.
#   web <shot-name> <extra query> <wait expression>
web() {
  local name="$1"; local query="${2:-}"; local wait="${3:-window.client \&\& window.client.getStatus()===\"open\"}"
  node "$HERE/shot.mjs" \
    "http://localhost:$STATIC_PORT/demo/index.html?token=$TOKEN&endpoint=$HUB_WS&scope=$ROOM&doc=v-1001&name=web-dashboard${query:+&$query}" \
    "$WORK/shots/$name.png" "$wait" "${4:-1800}"
}

wait_for_port() {
  local port="$1"; local tries=80
  while [ $tries -gt 0 ]; do
    if curl -fsS "http://127.0.0.1:$port/healthz" >/dev/null 2>&1; then return 0; fi
    tries=$((tries-1)); sleep 0.2
  done
  echo "port $port never came up" >&2
  return 1
}

stop_all() {
  [ -n "${HUB_PID:-}" ] && kill "$HUB_PID" 2>/dev/null
  [ -n "${LINK_PID:-}" ] && kill "$LINK_PID" 2>/dev/null
  [ -n "${STATIC_PID:-}" ] && kill "$STATIC_PID" 2>/dev/null
  [ -n "${CHROME_PID:-}" ] && kill "$CHROME_PID" 2>/dev/null
  wait 2>/dev/null
  return 0
}
