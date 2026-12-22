#!/bin/bash
# Re-run the whole feature exercise against a DEBUG build with HKM_MEM_STRICT=1.
# A leak makes the command exit 70 and the DebugAllocator prints the allocation's
# stack to stderr, so both the status and the transcript are evidence.
set -u
# Where this run keeps its realms, captures and logs. Override with HKMTEST_DIR.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
W="${HKMTEST_DIR:-$HERE/work}"
mkdir -p "$W/bin"
for f in harness.sh e2e.sh e2e2.sh e2e3.sh leakrun.sh macleaks.sh serveleak.sh ansi2html.py report.py; do
  [ -e "$W/bin/$f" ] || ln -sf "$HERE/$f" "$W/bin/$f" 2>/dev/null || true
done
export HKM="${HKM_DEBUG:-$W/dbg/bin/hkm}"
export HKM_MEM_STRICT=1
for part in 1 2 3; do
  case $part in
    1) S=e2e.sh;  C="$W/leak1" ;;
    2) S=e2e2.sh; C="$W/leak2" ;;
    3) S=e2e3.sh; C="$W/leak3" ;;
  esac
  echo "######## leak pass: $S ########"
  CAP="$C" bash "$HERE/$S" 2>&1 | tail -6
  echo "---- exit-70 steps in $C ----"
  grep -P '\t70\t' "$C/index.tsv" || echo "   none"
  echo "---- leak reports in captured output ----"
  grep -ril 'memory leak\|leaked\|Leak detected' "$C" | head -20 || true
done
