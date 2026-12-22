#!/bin/bash
# Capture harness: every step is recorded as cmd / out / rc under $CAP.
# Usage: source harness.sh ; sec "Title" ; step "label" cmd args...
CAP="${CAP:?CAP must be set}"
mkdir -p "$CAP"
: > "$CAP/index.tsv"
STEP=0
SECTION="(none)"
FAILED=0

sec() { SECTION="$1"; }

# step <label> <expect-rc> -- command...
step() {
  local label="$1"; shift
  local expect="$1"; shift
  [ "$1" = "--" ] && shift
  STEP=$((STEP+1))
  local id
  id=$(printf '%03d' "$STEP")
  local out="$CAP/$id.out"
  printf '%s' "$*" > "$CAP/$id.cmd"
  if [ "${PTY:-0}" = "1" ]; then
    # `script` copies the terminal settings of its OWN stdin, so stdin must be
    # a tty or a character device — a socket (a CI runner, an agent harness)
    # makes it exit with "tcgetattr/ioctl: Operation not supported".
    COLUMNS=100 script -q /dev/null "$@" < /dev/null > "$out" 2>&1
  else
    "$@" > "$out" 2>&1
  fi
  local rc=$?
  echo "$rc" > "$CAP/$id.rc"
  printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$SECTION" "$label" "$rc" "$expect" >> "$CAP/index.tsv"
  if [ "$expect" != "any" ] && [ "$rc" != "$expect" ]; then
    FAILED=$((FAILED+1))
    echo "MISMATCH $id [$label] rc=$rc expected=$expect"
    sed -n '1,25p' "$out"
  fi
  return 0
}

# shell_step <label> <expect-rc> <shell-string>  — for pipes/redirection
shell_step() {
  local label="$1"; local expect="$2"; local cmdstr="$3"
  STEP=$((STEP+1))
  local id; id=$(printf '%03d' "$STEP")
  local out="$CAP/$id.out"
  printf '%s' "$cmdstr" > "$CAP/$id.cmd"
  if [ "${PTY:-0}" = "1" ]; then
    COLUMNS=100 script -q /dev/null bash -c "$cmdstr" < /dev/null > "$out" 2>&1
  else
    bash -c "$cmdstr" > "$out" 2>&1
  fi
  local rc=$?
  echo "$rc" > "$CAP/$id.rc"
  printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$SECTION" "$label" "$rc" "$expect" >> "$CAP/index.tsv"
  if [ "$expect" != "any" ] && [ "$rc" != "$expect" ]; then
    FAILED=$((FAILED+1))
    echo "MISMATCH $id [$label] rc=$rc expected=$expect"
    sed -n '1,25p' "$out"
  fi
  return 0
}
