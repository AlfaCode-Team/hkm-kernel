# ---------------------------------------------------------------------------
# Homebrew formula for the HKM kernel.
#
#   brew tap alfacode-team/hkm https://github.com/AlfaCode-Team/hkm-kernel
#   brew trust alfacode-team/hkm
#   brew install hkm
#
# The `brew trust` step is required: Homebrew 6 refuses to load a formula from a
# third-party tap until it is trusted, and it refuses at `brew install` — so
# `brew tap` reports success and the failure surfaces one command later.
#
# This repository doubles as its own tap: Homebrew reads formulae from a
# `HomebrewFormula/` directory in any tapped repo, so there is no second
# `homebrew-hkm` repo to keep in sync with releases.
#
# `url` and `sha256` are rewritten on every release by tools/homebrew-bump.sh,
# driven from the `homebrew` job in .github/workflows/release.yml. Do not hand-
# edit them — bump the release and let the job commit the result.
#
# A release's digest cannot exist before the release does, so that job runs
# AFTER publishing and lands the result on main: directly when the token is
# allowed to, otherwise as an automatic pull request. Nothing here is ever a
# number a human is expected to paste in.
#
# WHY A PREBUILT TARBALL AND NOT A SOURCE BUILD
# ---------------------------------------------
# The launcher is Zig, pinned to a *dev* toolchain (tools/.zig-version) for the
# new `std.Io` API. Homebrew's `zig` formula tracks stable releases, which
# cannot compile this tree at all — so the formula consumes the same universal
# Mach-O every other macOS install path gets, and does the one thing that
# genuinely must happen on the target machine: resolve vendor/ against the PHP
# Homebrew just installed.
# ---------------------------------------------------------------------------
class Hkm < Formula
  desc "CLI for the HKM kernel, a modular PHP service platform"
  homepage "https://github.com/AlfaCode-Team/hkm-kernel"
  url "https://github.com/AlfaCode-Team/hkm-kernel/releases/download/v1.24.2/hkm-kernel-1.24.2-macos-universal.tar.gz"
  sha256 "750f2d2d534b397bbcb9e13cd4a373a3a2e520198222561d199f502ffe49278b"
  license "MIT"

  livecheck do
    url :stable
    strategy :github_latest
  end

  # composer is NOT a dependency any more. Dependencies are resolved by ppkg,
  # which is compiled into the hkm launcher itself and also fetched by the
  # kernel's install.sh below — so neither this build nor `hkm new` afterwards
  # needs Composer on the machine. composer.json and composer.lock are
  # unchanged; ppkg reads Composer's own files.
  #
  # php is still the runtime the kernel dispatches every command to. :macos
  # because the release asset is a universal Mach-O (arm64 + x86_64) wrapped in
  # an .app bundle — there is nothing in it for Linux.
  #
  # Ordering is alphabetical, including the requirement, per brew style.
  depends_on :macos
  depends_on "php"

  def install
    # Reshape the .app into the bin/ + lib/ pairing the launcher already knows.
    # tools/src/lib/kernel.zig selfLocateRoot() probes "<parent-of-exe-dir>/lib/
    # hkm-kernel", so a binary at libexec/bin/hkm finds libexec/lib/hkm-kernel
    # with no env var and no config file — the same relative layout
    # tools/install.sh produces.
    kernel = libexec/"lib/hkm-kernel"
    # The brace pattern, not a bare `*`: `Dir[...]` with `*` does NOT match
    # dotfiles, and this bundle has one that decides whether the install works
    # at all — `.ppkg-version`, the ppkg pin that `install.sh` below reads.
    # v1.24.1 shipped that file for the first time and `brew upgrade hkm` died
    # on "no .ppkg-version in this bundle": the glob had been correct only for
    # as long as nothing in the bundle began with a dot, and it dropped the new
    # file in silence. `{.[^.]*,*}` takes dotfiles too and matches neither `.`
    # nor `..`. The other installers were never affected — install.sh and
    # install-macos.sh `cp -R` the directory itself.
    kernel.install Dir["HKM.app/Contents/Resources/opt/hkm-kernel/{.[^.]*,*}"]
    (libexec/"bin").install "HKM.app/Contents/MacOS/hkm",
                            "HKM.app/Contents/MacOS/hkm-config"

    # vendor/ is deliberately not shipped in the tarball — it is resolved here
    # so the autoloader matches the exact PHP this formula just depended on.
    # Reuse the kernel's own install.sh rather than restating resolver flags:
    # it is the same script the .deb postinst and install-macos.sh run. It
    # fetches a checksum-verified ppkg for this platform when none is on PATH.
    #
    # COMPOSER_HOME is still set, and is still read: ppkg honours it (along with
    # COMPOSER_CACHE_DIR and the rest of the COMPOSER_* set) precisely so an
    # existing Composer setup keeps working. Pointing it inside buildpath keeps
    # the build from writing to the real user's home.
    ENV["COMPOSER_HOME"] = buildpath/"composer-home"
    system kernel/"install.sh"

    # Wrapper scripts, not symlinks. Two independent reasons:
    #
    # 1. The launcher self-locates from its OWN executable path, and macOS's
    #    `_NSGetExecutablePath` is not guaranteed to resolve through a symlink
    #    the way Linux's /proc/self/exe does. Brew's bin/ is symlinked into
    #    HOMEBREW_PREFIX, so a symlinked launcher risks computing its directory
    #    as the prefix bin and never finding lib/hkm-kernel beside it.
    #
    # 2. HKM_USERDATA_DIR. Left unset, the project registry defaults to
    #    <kernel>/projects/projects.json (tools/src/lib/registry.zig) — inside
    #    the Cellar, which `brew upgrade` deletes wholesale. Defaulting it here
    #    puts the registry under XDG data instead, so upgrades stop destroying
    #    the list of registered projects. A real environment variable still
    #    wins, as does an HKM_USERDATA_DIR pinned in ~/.config/hkm/config.env.
    %w[hkm hkm-config].each do |exe|
      # The mkdir is not belt-and-braces: on a machine that has never run hkm
      # the directory does not exist yet, and an absent userdata dir is a HARD
      # `hkm doctor` failure ("the registry cannot be updated"). Creating it
      # here is what makes `brew install hkm && hkm doctor` green on a first
      # run. Failure to create it is swallowed so a read-only HOME degrades to
      # that same diagnosable state instead of breaking every command.
      (bin/exe).write <<~SH
        #!/bin/sh
        : "${HKM_USERDATA_DIR:=${XDG_DATA_HOME:-$HOME/.local/share}/hkm}"
        export HKM_USERDATA_DIR
        [ -d "$HKM_USERDATA_DIR" ] || mkdir -p "$HKM_USERDATA_DIR" 2>/dev/null || true
        exec "#{libexec}/bin/#{exe}" "$@"
      SH
      (bin/exe).chmod 0755
    end
  end

  def caveats
    <<~EOS
      The project registry is kept outside the Cellar so `brew upgrade` cannot
      destroy it:
        #{ENV.fetch("XDG_DATA_HOME", "~/.local/share")}/hkm

      Confirm the runtime — PHP version, required extensions, vendor/ — with:
        hkm doctor
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/hkm --version")

    # Proves the reshaped layout self-locates: `hkm-config check` resolves the
    # kernel root relative to the launcher, and reports the vendor/ built above.
    output = shell_output("#{bin}/hkm-config check")
    assert_match "vendor/autoload.php", output
    assert_match (libexec/"lib/hkm-kernel").to_s, output
  end
end
