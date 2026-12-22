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
# covered by it, which is why the sync engine's files need one line rather than
# twenty-five. THAT CLAIM IS CHECKED HERE, not assumed: an earlier version of
# this script took it on trust, and eight files beside `sync/root.zig` were
# named by no aggregator at all. Their 187 test blocks never compiled, and
# `zig build test` reported a green suite — including the one test that keeps
# the C ABI in step with `include/hkmsync.h`. A check that trusts the thing it
# is checking is not a check.
#
# An aggregator "forces" a neighbour in one of two ways, both of which count:
#
#     _ = @import("blob.zig");                      // directly
#     pub const ids = @import("ids.zig");  ... _ = ids;   // through its alias
#
# Exit 0 = every file is reachable. Exit 1 = the names it printed are not.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/../src"
MANIFEST="$SRC/tests.zig"

[ -f "$MANIFEST" ] || { echo "ERROR: no $MANIFEST"; exit 1; }

missing=0

# The set of files an aggregator forces: direct `_ = @import("x.zig")`, plus
# every `_ = alias;` resolved through that file's own `const alias = @import`.
forced_imports() {
  awk '
    # Direct: _ = @import("x.zig");
    match($0, /_[ \t]*=[ \t]*@import\("[^"]+"\)/) {
      s = substr($0, RSTART, RLENGTH)
      sub(/.*@import\("/, "", s); sub(/"\).*/, "", s)
      print s
      next
    }
    # Alias:  [pub] const ident = @import("x.zig");
    match($0, /const[ \t]+[A-Za-z_][A-Za-z0-9_]*[ \t]*=[ \t]*@import\("[^"]+"\)/) {
      t = substr($0, RSTART, RLENGTH)
      id = t; sub(/^const[ \t]+/, "", id); sub(/[ \t]*=.*/, "", id)
      f = t; sub(/.*@import\("/, "", f); sub(/"\).*/, "", f)
      alias[id] = f
      next
    }
    # Use of an alias: _ = ident;
    match($0, /^[ \t]*_[ \t]*=[ \t]*[A-Za-z_][A-Za-z0-9_]*[ \t]*;/) {
      t = substr($0, RSTART, RLENGTH)
      sub(/^[ \t]*_[ \t]*=[ \t]*/, "", t); sub(/[ \t]*;.*/, "", t)
      used[t] = 1
      next
    }
    END { for (u in used) if (u in alias) print alias[u] }
  ' "$1" | sort -u
}

# Does $2 appear in the newline-separated set $1?
in_set() {
  printf '%s\n' "$1" | grep -qx -- "$2"
}

# Every .zig beside an aggregator must be forced BY that aggregator, and a
# subdirectory is covered only by a nested root.zig the parent forces.
check_aggregator() {
  # `local` matters: this function recurses into nested aggregators, and a
  # shared `prefix` would leave the parent's directory loop walking the child's.
  local agg_dir="$1"    # relative to $SRC, no trailing slash, "" for src itself
  local agg_file="$2"   # relative to $SRC
  local prefix="" forced path base sub name orphan
  [ -n "$agg_dir" ] && prefix="$agg_dir/"

  forced="$(forced_imports "$SRC/$agg_file")"

  for path in "$SRC/$prefix"*.zig; do
    [ -e "$path" ] || continue
    base="$(basename "$path")"
    [ "$prefix$base" = "$agg_file" ] && continue
    if ! in_set "$forced" "$base"; then
      echo "MISSING from $agg_file: $prefix$base"
      echo "    add   _ = @import(\"$base\");   to its test block"
      missing=$((missing + 1))
    fi
  done

  for sub in "$SRC/$prefix"*/; do
    [ -d "$sub" ] || continue
    name="$(basename "$sub")"
    if in_set "$forced" "$name/root.zig"; then
      check_aggregator "$prefix$name" "$prefix$name/root.zig"
    else
      while IFS= read -r orphan; do
        echo "MISSING from $agg_file: $orphan (no aggregator covers $prefix$name/)"
        missing=$((missing + 1))
      done < <(cd "$SRC" && find "$prefix$name" -name '*.zig' | sed 's|^\./||' | sort)
    fi
  done
}

# ── 1. Every file is named somewhere in tests.zig, or sits under a covered root
covered_roots=()
while IFS= read -r line; do
  covered_roots+=("${line%/root.zig}/")
done < <(grep -oE '@import\("[^"]+/root\.zig"\)' "$MANIFEST" | sed -E 's/@import\("([^"]+)"\)/\1/')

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

# ── 2. Each covered root really does force every file in its own tree
for root in ${covered_roots[@]+"${covered_roots[@]}"}; do
  dir="${root%/}"
  check_aggregator "$dir" "$dir/root.zig"
done

if [ "$missing" -ne 0 ]; then
  echo
  echo "$missing file(s) are compiled but never analysed by the test step."
  echo "A file that is not analysed contributes no tests, and the suite stays green."
  exit 1
fi

echo "test manifest: every source file is reachable, and every aggregator names its own tree"
