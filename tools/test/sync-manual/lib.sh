#!/bin/bash
# Paths and the capture harness for the manual run.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS="$(cd "$HERE/../.." && pwd)"

HKM="${HKM:-$TOOLS/zig-out/bin/hkm}"
WORK="${HKMMAN_DIR:-$HERE/work}"
export CAP="${CAP:-$WORK/cap}"

PORT="${PORT:-9831}"          # the server everything talks to
PORT2="${PORT2:-9832}"        # the membership-enforced server
TLS_PORT="${TLS_PORT:-9843}"  # nginx http{}: TLS for browsers and the SDKs
TLS_LINE="${TLS_LINE:-9844}"  # nginx stream{}: TLS for `hkm sync` CLI clients
SOCK="$WORK/run/sync.sock"

REALM="$WORK/realm"           # the realm the server serves
CLINIC="$WORK/clinic"         # the clinic desktop: a client replica
BRANCH="$WORK/branch"         # a branch laptop: another client replica
BRANCH2="$WORK/branch2"       # a throwaway, for one-off probes
SCOPE="acme.clinic.triage"
SCOPE2="acme.clinic.records"

# shellcheck source=../sync-feature/harness.sh
source "$HERE/../sync-feature/harness.sh"

# A `hkm` on PATH carrying HKM_SYNC_DIR, so every transcript reads exactly as
# the manual tells you to type it — `hkm sync get visits v-1`, with no --dir
# repeated on every line. Nothing outside $WORK is written: the manual tells the
# reader to export the variable in their own shell, and this is how the captures
# show what that looks like afterwards.
make_hkm() {
  mkdir -p "$WORK/bin"
  cat > "$WORK/bin/hkm" <<WRAP
#!/bin/bash
export HKM_SYNC_DIR="$REALM"
exec "$HKM" "\$@"
WRAP
  chmod +x "$WORK/bin/hkm"
  PATH="$WORK/bin:$PATH"
  export PATH
}

wait_for_port() {
  local port="$1" tries=80
  while [ $tries -gt 0 ]; do
    curl -fsS "http://127.0.0.1:$port/healthz" >/dev/null 2>&1 && return 0
    tries=$((tries-1)); sleep 0.2
  done
  echo "port $port never came up" >&2
  return 1
}

wait_for_tls() {
  local port="$1" tries=80
  while [ $tries -gt 0 ]; do
    curl -fsSk "https://127.0.0.1:$port/healthz" >/dev/null 2>&1 && return 0
    tries=$((tries-1)); sleep 0.2
  done
  echo "TLS port $port never came up" >&2
  return 1
}

# Start and stop the main server between chapters, so a chapter can change the
# flags it runs under without the next one inheriting them.
start_server() {
  "$HKM" sync serve --dir "$REALM" --listen "127.0.0.1:$PORT" "$@" \
    > "$WORK/log/serve.log" 2>&1 &
  SERVER_PID=$!
  wait_for_port "$PORT"
}

stop_server() {
  [ -n "${SERVER_PID:-}" ] && kill "$SERVER_PID" 2>/dev/null
  wait "${SERVER_PID:-}" 2>/dev/null
  SERVER_PID=""
  sleep 0.4
  return 0
}

stop_all() {
  [ -n "${SERVER_PID:-}" ] && kill "$SERVER_PID" 2>/dev/null
  [ -n "${SERVER2_PID:-}" ] && kill "$SERVER2_PID" 2>/dev/null
  [ -n "${NGINX_CONF:-}" ] && nginx -c "$NGINX_CONF" -s quit 2>/dev/null
  wait 2>/dev/null
  return 0
}
