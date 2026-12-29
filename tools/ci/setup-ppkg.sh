#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# setup-ppkg.sh — install the PINNED ppkg release in CI.
#
# ppkg replaces Composer in this repository: `ppkg install` builds vendor/,
# `ppkg validate` checks composer.json and `ppkg audit` is the CVE gate. The
# manifest format does NOT change — composer.json and composer.lock stay exactly
# as they are, because ppkg reads Composer's own files.
#
# The version is pinned in tools/.ppkg-version and nowhere else. ppkg's own
# docs/COMPOSER-PARITY.md R15 says version pinning is one decision taken once;
# this is that one place, and tools/templates/install-kernel.sh reads the same
# file so CI and a user's machine can never drift onto different ppkg builds.
#
# WHY A DOWNLOAD AND NOT A BUILD: modules/hkm-ppkg is a submodule and could be
# compiled here, but that needs the pinned Zig toolchain, which would put a Zig
# install in front of every PHP job for a binary upstream already publishes for
# this platform. The PHP jobs stay PHP jobs.
#
# EVERY download is checksum-verified against the release's own SHA256SUMS. An
# unverified package manager is a supply-chain hole: it is the process that then
# writes every other dependency onto the machine, so this script refuses rather
# than falling back to an unverified copy.
#
# Adds the extracted directory to GITHUB_PATH (or prints it when run locally).
# ---------------------------------------------------------------------------
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VER="$(tr -d '[:space:]' < "$HERE/../.ppkg-version")"
REPO="${PPKG_REPO:-AlfaCode-Team/hkm-ppkg}"
BASE="${PPKG_DIST_URL:-https://github.com/$REPO/releases/download/v$VER}"

case "$(uname -s)" in
  Linux)  POS=linux ;;
  Darwin) POS=macos ;;
  *) echo "setup-ppkg: unsupported OS $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -m)" in
  x86_64|amd64)  PARCH=x86_64 ;;
  arm64|aarch64) PARCH=aarch64 ;;
  armv7l)        PARCH=armv7 ;;
  riscv64)       PARCH=riscv64 ;;
  *) echo "setup-ppkg: unsupported arch $(uname -m)" >&2; exit 1 ;;
esac

ASSET="ppkg-$POS-$PARCH.tar.gz"
DEST="${RUNNER_TEMP:-/tmp}/ppkg-$VER"
mkdir -p "$DEST"
cd "$DEST"

echo "setup-ppkg: fetching $ASSET from v$VER"
curl -fsSL -o "$ASSET"     "$BASE/$ASSET"
curl -fsSL -o SHA256SUMS   "$BASE/SHA256SUMS"

# Verify BEFORE extracting: a tarball is unpacked by code that trusts it.
WANT="$(awk -v a="$ASSET" '$2 == a || $2 == "*"a {print $1}' SHA256SUMS | head -1)"
if [ -z "$WANT" ]; then
  echo "setup-ppkg: $ASSET is not listed in SHA256SUMS for v$VER" >&2
  exit 1
fi
if command -v sha256sum >/dev/null 2>&1; then
  GOT="$(sha256sum "$ASSET" | awk '{print $1}')"
else
  GOT="$(shasum -a 256 "$ASSET" | awk '{print $1}')"
fi
if [ "$WANT" != "$GOT" ]; then
  echo "setup-ppkg: checksum mismatch for $ASSET" >&2
  echo "  expected $WANT" >&2
  echo "  got      $GOT" >&2
  exit 1
fi
echo "setup-ppkg: checksum ok ($GOT)"

tar xzf "$ASSET"
BIN="$(find "$DEST" -type f -name ppkg -perm -u+x | head -1)"
[ -n "$BIN" ] || { echo "setup-ppkg: no ppkg binary inside $ASSET" >&2; exit 1; }
DIR="$(dirname "$BIN")"

# Confirm the binary we just installed is the version we pinned. A release
# asset carrying some other build must not pass silently.
HAVE="$("$BIN" --version 2>/dev/null | awk '{print $2}' | head -1)"
if [ "$HAVE" != "$VER" ]; then
  echo "setup-ppkg: pinned $VER but the asset reports '$HAVE'" >&2
  exit 1
fi

if [ -n "${GITHUB_PATH:-}" ]; then
  echo "$DIR" >> "$GITHUB_PATH"
  echo "setup-ppkg: ppkg $VER on PATH"
else
  echo "$DIR"
fi
