#!/usr/bin/env sh
# ---------------------------------------------------------------------------
# install.sh — finalize an HKM kernel install by resolving PHP dependencies.
# Run ONCE after extracting the bundle (macOS/Windows-git-bash/manual Linux).
# The Debian .deb runs this logic automatically in its postinst.
#
#   cd <kernel dir>   # the folder holding composer.json (…/opt/hkm-kernel)
#   ./install.sh
#
# Requires on the TARGET machine: php >= 8.4, plus network access to download
# packages. vendor/ is intentionally NOT shipped — it is built here so the
# runtime matches the target's exact PHP.
#
# DEPENDENCIES ARE RESOLVED BY ppkg, NOT COMPOSER. composer.json and
# composer.lock are unchanged: ppkg reads Composer's own manifest and lock, so
# this is a different program doing the same job on the same files. A system
# composer is no longer consulted, and none is installed.
#
# ppkg is a single static binary with no PHP or PHP-extension requirements of
# its own, which is why it can be fetched before anything else is resolved —
# the composer.phar bootstrap this replaced needed a working PHP with ext-zip
# and ext-openssl just to unpack itself, and failed on Windows for that reason.
# ---------------------------------------------------------------------------
set -eu

DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

command -v php >/dev/null 2>&1 || { echo "error: php not found on PATH (need >= 8.4)"; exit 1; }

# If the bundle was built with MODULES=git, the composer PATH-repository modules
# were NOT shipped — fetch each at its pinned commit from GitHub. Skipped when
# modules/ was bundled (no modules.lock present).
if [ -f modules.lock ]; then
  command -v git >/dev/null 2>&1 || { echo "error: git required to fetch modules (modules.lock present)"; exit 1; }
  while read -r mpath murl msha; do
    [ -z "${mpath:-}" ] && continue
    if [ -f "$mpath/composer.json" ]; then continue; fi   # already present
    echo "Fetching module $mpath @ $(echo "$msha" | cut -c1-10) …"
    rm -rf "$mpath"
    git clone --quiet "$murl" "$mpath"
    git -C "$mpath" checkout --quiet "$msha"
    rm -rf "$mpath/.git"
  done < modules.lock
fi

# Locate ppkg: a system binary, else one already fetched next to this script,
# else download the PINNED release for this platform.
#
# The pin lives in .ppkg-version, shipped in the bundle from tools/.ppkg-version
# so a bundle resolves with the ppkg it was built against. Missing (an older
# bundle, or a hand-assembled tree), PPKG_VERSION covers it.
PPKG_VERSION="${PPKG_VERSION:-}"
if [ -z "$PPKG_VERSION" ] && [ -f .ppkg-version ]; then
  PPKG_VERSION="$(tr -d '[:space:]' < .ppkg-version)"
fi
: "${PPKG_VERSION:?no .ppkg-version in this bundle; set PPKG_VERSION=x.y.z}"
PPKG_REPO="${PPKG_REPO:-AlfaCode-Team/hkm-ppkg}"

if command -v ppkg >/dev/null 2>&1; then
  PPKG="ppkg"
elif [ -x ./ppkg ]; then
  PPKG="./ppkg"
else
  case "$(uname -s)" in
    Linux)  POS=linux ;;
    Darwin) POS=macos ;;
    *)      POS=linux ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64)  PARCH=x86_64 ;;
    arm64|aarch64) PARCH=aarch64 ;;
    armv7l)        PARCH=armv7 ;;
    riscv64)       PARCH=riscv64 ;;
    *) echo "error: no ppkg build for $(uname -m); install ppkg manually"; exit 1 ;;
  esac
  ASSET="ppkg-$POS-$PARCH.tar.gz"
  BASE="https://github.com/$PPKG_REPO/releases/download/v$PPKG_VERSION"
  echo "ppkg not found - fetching $ASSET (v$PPKG_VERSION)..."
  command -v curl >/dev/null 2>&1 || { echo "error: curl required to fetch ppkg"; exit 1; }
  curl -fsSL -o "$ASSET"   "$BASE/$ASSET"
  curl -fsSL -o SHA256SUMS "$BASE/SHA256SUMS"

  # Verify BEFORE extracting. This binary is about to write every other
  # dependency onto the machine, so an unverified copy is not acceptable and
  # there is no fallback to one.
  WANT="$(awk -v a="$ASSET" '$2 == a || $2 == "*"a {print $1}' SHA256SUMS | head -1)"
  if command -v sha256sum >/dev/null 2>&1; then
    GOT="$(sha256sum "$ASSET" | awk '{print $1}')"
  else
    GOT="$(shasum -a 256 "$ASSET" | awk '{print $1}')"
  fi
  if [ -z "$WANT" ] || [ "$WANT" != "$GOT" ]; then
    echo "error: checksum check failed for $ASSET"
    echo "  expected ${WANT:-<not listed in SHA256SUMS>}"
    echo "  got      $GOT"
    rm -f "$ASSET" SHA256SUMS
    exit 1
  fi
  # Say so. A verification that prints nothing when it passes leaves no trace
  # that it ran, and the install log is the only record anyone has afterwards.
  echo "      checksum ok ($GOT)"
  tar xzf "$ASSET"
  FOUND="$(find . -type f -name ppkg -perm -u+x | head -1)"
  [ -n "$FOUND" ] || { echo "error: no ppkg binary inside $ASSET"; exit 1; }
  mv "$FOUND" ./ppkg
  chmod +x ./ppkg
  rm -f "$ASSET" SHA256SUMS
  PPKG="./ppkg"
fi

echo "Resolving PHP dependencies (ppkg install --no-dev)..."
# No COMPOSER_ALLOW_SUPERUSER here: ppkg does not read it (VERIFIED against its
# source) because it never refuses to run as root in the first place, which is
# what makes it usable straight from a .deb postinst.
$PPKG install \
  --no-dev --optimize-autoloader --no-interaction --prefer-dist

echo "Done. vendor/ is ready. Verify with:  hkm doctor"
