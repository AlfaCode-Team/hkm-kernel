#!/usr/bin/env bash
# Every source file must be reachable from the test aggregator.
#
# Zig collects tests only from files it actually analyses, and analysis is lazy:
# a file imported but never referenced contributes NOTHING, its tests included.
# `src/tests.zig` therefore names every file by hand — and a file forgotten
# there does not fail the build, it quietly stops being tested. That is the one
# failure mode a test suite must not have, so this walks the tree and compares.
#
# A directory with its own aggregator (`<dir>/root.zig`, listed in tests.zig) is
# covered by it: that root references every file beside it, which is why the
# sync engine's eighteen files need one line rather than eighteen.
#
# Exit 0 = every file is reachable. Exit 1 = the names it printed are not.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/../src"
MANIFEST="$SRC/tests.zig"

[ -f "$MANIFEST" ] || { echo "ERROR: no $MANIFEST"; exit 1; }

# Directories whose root.zig the manifest lists — those cover their whole tree.
covered_roots=()
while IFS= read -r line; do
  covered_roots+=("${line%/root.zig}/")
done < <(grep -oE '@import\("[^"]+/root\.zig"\)' "$MANIFEST" | sed -E 's/@import\("([^"]+)"\)/\1/')

missing=0
while IFS= read -r rel; do
  case "$rel" in
    main.zig|tests.zig) continue ;;
  esac

  for root in ${covered_roots[@]+"${covered_roots[@]}"}; do
    case "$rel" in
      "$root"*) continue 2 ;;
    esac
  done

  if ! grep -q "\"$rel\"" "$MANIFEST"; then
    echo "MISSING from src/tests.zig: $rel"
    missing=$((missing + 1))
  fi
done < <(cd "$SRC" && find . -name '*.zig' | sed 's|^\./||' | sort)

if [ "$missing" -ne 0 ]; then
  echo
  echo "$missing file(s) are compiled but never analysed by the test step."
  echo "Add a line for each to src/tests.zig:   _ = @import(\"<path>\");"
  exit 1
fi

echo "test manifest: every source file is reachable from src/tests.zig"
