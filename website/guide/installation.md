# Installation

Get the HKM Kernel running on your machine and verify that all dependencies are available. This guide covers OS-specific installers, requirements, and upgrade paths.

## System requirements

HKM requires **PHP 8.4.1 or later** plus several mandatory extensions and at least one PDO database driver.

### Required

- **PHP** ≥ 8.4.1
- **Extensions:** `json`, `mbstring`, `ctype`, `tokenizer`, `filter`, `pdo`, `openssl`, `curl`, `fileinfo`
- **One PDO driver:** `mysql` · `pgsql` · `sqlite` · `sqlsrv`

### Optional (for added features)

- `redis` — in-memory cache and queue backend
- `swoole` or `openswoole` — long-lived HTTP/worker server
- `gd` — image manipulation
- `intl` — internationalization

Run `hkm doctor` after installation to verify your environment.

## Install the native launcher

HKM ships as a **native cross-platform CLI** (`hkm`) built with Zig. There is no Composer bootstrapping; you install and upgrade it like a Go or Rust binary.

### macOS (Homebrew) — fastest

```bash
brew tap alfacode-team/hkm https://github.com/AlfaCode-Team/hkm-kernel
brew trust alfacode-team/hkm
brew install hkm
```

The `brew trust` step is required. Homebrew 6 refuses to load a formula from a third-party tap until you trust it, and it refuses at `brew install` time, not at `brew tap`.

### Linux (Debian / Ubuntu / Kali)

Download the latest `.deb` package from [Releases](https://github.com/AlfaCode-Team/hkm-kernel/releases):

```bash
sudo apt install ./hkm-kernel_<version>_amd64.deb
hkm doctor        # verify PHP + extensions
```

### macOS (installer script) — no root

The installer runs without `sudo` and puts `hkm` and `hkm-config` on your `PATH`:

```bash
curl -fsSL https://github.com/AlfaCode-Team/hkm-kernel/releases/latest/download/install-macos.sh | sh
```

This method adds the tools to `~/Applications` (your home directory), not `/Applications`. Re-running the script upgrades an existing install in place.

For a machine-wide install to `/Applications`, pass `--system`:

```bash
curl -fsSL https://github.com/AlfaCode-Team/hkm-kernel/releases/latest/download/install-macos.sh | sh -s -- --system
```

### macOS (manual)

Extract `hkm-kernel-<version>-macos-universal.tar.gz` to any directory:

```bash
tar xzf hkm-kernel-<version>-macos-universal.tar.gz
cd hkm-kernel
./HKM.app/Contents/Resources/opt/hkm-kernel/install.sh
# Then add the bin/ directory to your PATH
```

The launcher self-locates its kernel, so the bundle works from any directory.

### Windows (.msi) — recommended

Download `hkm-kernel-<version>-windows-x64.msi` from [Releases](https://github.com/AlfaCode-Team/hkm-kernel/releases) and double-click it. You do not need PHP or Composer first; the installer gets them:

- asks **who to install for**. **Just me** (the default) needs no admin rights and installs into `%LOCALAPPDATA%\Programs\HKM`. **Everyone on this computer** asks for admin rights and installs into `C:\Program Files\HKM`, on the machine `PATH`. With "everyone", each user should run `hkm-config check` once so their project list is kept in their own `%LOCALAPPDATA%\HKM\data`
- downloads a private **PHP 8.4** into `HKM\php\` and writes its `php.ini` with the extensions the kernel needs (openssl, curl, mbstring, fileinfo, zip, pdo_mysql, pdo_sqlite), plus the optional ones the PHP download includes: **gd, intl, sodium** and **opcache**
- downloads **redis** (`php_redis.dll`) and **swoole** (`php_swoole.dll`) built for that exact PHP from PHP's official Windows PECL builds. These steps are optional: if one can't be downloaded, the install continues without it. Set `HKM_SKIP_REDIS=1` or `HKM_SKIP_SWOOLE=1` to skip one.
- installs the Microsoft Visual C++ runtime if PHP needs it. That step asks for admin permission once.
- downloads **Composer** into `HKM\composer\` and runs `composer install` for the kernel
- adds `HKM`, `HKM\php` and `HKM\composer` to `PATH` (yours for "just me", the machine's for "everyone"), and sets `HKM_PHP_BIN` so `hkm` always uses that PHP, even if an older one is earlier on `PATH`

Then open a **new** terminal (so it sees the new `PATH`) and run `hkm doctor`.

Silent and offline installs:

```powershell
# silent, just for you, with a log
msiexec /i hkm-kernel-<version>-windows-x64.msi /qn /l*v install.log

# silent, for everyone (run from an administrator terminal)
msiexec /i hkm-kernel-<version>-windows-x64.msi ALLUSERS=1 /qn /l*v install.log

# no internet for PHP: hand it a PHP 8.4 x64 Non Thread Safe zip
# (Composer still needs network to fetch the kernel's packages)
msiexec /i hkm-kernel-<version>-windows-x64.msi HKM_PHP_ZIP=C:\Downloads\php-8.4-nts-Win32-vs17-x64.zip
```

If any step fails, the installer rolls back completely. `%TEMP%\hkm-kernel-setup.log` says which step failed and why (`C:\Windows\Temp\hkm-kernel-setup.log` for an "everyone" install).

**Upgrading:** run the newer `.msi`. PHP and Composer are reused, and only the kernel and its `vendor\` are refreshed.
**Uninstalling:** *Settings → Apps → HKM Kernel*. This removes the files, PHP, Composer, `vendor\`, the `PATH` entries and `HKM_PHP_BIN`. It keeps your project registry (`hkm-kernel\projects\projects.json` and `platform.json`), so a reinstall finds your projects again.

### Windows (.zip) — with your own PHP

Use this if you already manage PHP yourself. Install PHP 8.4 first: the "VS17 x64 Non Thread Safe" zip from [windows.php.net](https://windows.php.net/download/), `choco install php`, or `winget install PHP.PHP.8.4`. Then open a new terminal and run:

```powershell
Expand-Archive hkm-kernel-<version>-windows-x86_64.zip -DestinationPath C:\hkm
C:\hkm\hkm-kernel-win\hkm-kernel\install.bat
```

You can also double-click `install.bat`. Its window stays open at the end so you can read the result. It:

1. checks that `php` is on `PATH` and is 8.4.1 or newer
2. creates `php.ini` next to `php.exe` if PHP runs without one, or turns on the missing `extension=` lines in the one it loads (keeping a `.hkm-backup` copy). This covers the required extensions and the optional gd, intl, sodium and opcache. It then downloads redis for your PHP, which is optional and skipped if it can't be found.
3. runs `composer install`, downloading `composer.phar` if Composer is not installed
4. adds the folder holding `hkm.exe` to your user `PATH` (skip this with `install.bat --no-path`)

If PHP lives under `C:\Program Files`, run it from an administrator terminal so it can write `php.ini`. Do **not** set `HKM_KERNEL_HOME`: `hkm.exe` finds the `hkm-kernel\` folder next to it, and a pinned path keeps pointing at the old folder after you move or upgrade.

## Verify the installation

Run `hkm doctor` to check that PHP, extensions, and the kernel path are all correctly set up:

```bash
hkm doctor
```

This will:
- Verify PHP version and location
- Check all required extensions
- Confirm at least one PDO driver is available
- Locate the kernel installation
- Report on optional extensions

If any check fails, the output tells you exactly what is missing.

On Windows, `doctor` looks up programs the way `cmd.exe` does: it splits `PATH` on `;` and tries the `PATHEXT` suffixes, so it reports `php.exe`, `composer.bat` and `git.exe` by their real paths. Releases up to 1.22.1 split `PATH` on `:` instead, so they reported all of these as missing even when they were installed.

## Install layout

The launcher and kernel are two separate things:

```
~/.local/share/hkm/                    (or /opt/hkm-kernel on Linux)
  ├── bin/
  │   ├── hkm                          the launcher (Zig-built binary)
  │   └── hkm-config
  └── lib/hkm-kernel/
      ├── vendor/                      PHP dependencies (matched to your PHP)
      ├── src/                         kernel source code
      ├── modules/                     first-party packages
      ├── templates/                   scaffolding templates
      ├── composer.json
      └── ...
```

The launcher **self-locates** the kernel by looking for `../lib/hkm-kernel` relative to its own executable. This means:

- No environment variables required on a standard install
- Moving the bin/ and lib/ folders together keeps it working
- Homebrew and the installer script handle the layout automatically
- On Windows the layout is flatter: `hkm.exe` sits next to the `hkm-kernel\` folder, and the launcher looks there first. `hkm doctor` reports two scopes there: **user**, `%LOCALAPPDATA%\Programs\HKM\hkm-kernel` (where the `.msi` installs), and **system**, `%ProgramFiles%\HKM\hkm-kernel` (for a machine-wide copy). `HKM_PREFIX` moves the user one. The `.msi`'s **Just me** choice installs the first, **Everyone** the second. The config file is `%LOCALAPPDATA%\HKM\config.env` and `hkm-config check` keeps the project registry in `%LOCALAPPDATA%\HKM\data`, both outside the program folder. hkm 1.22.5 and older used `%USERPROFILE%\.config\hkm` and `%USERPROFILE%\.local\share\hkm`: the first `hkm` or `hkm-config` run of a newer version moves them.
- The installers add **swoole** on Windows, and `hkm run --swoole` works there. Swoole's native Windows build has no multi-process `Swoole\Http\Server`, so `app/swoole/index.php` serves with its coroutine server instead: **one process**, the kernel booted once, requests one at a time unless `SWOOLE_COROUTINE=true`. `HKM_WORKERS` and the other multi-process settings do not apply. For several worker processes, use WSL or Docker. OpenSwoole has no Windows build.

If you install to a non-standard location, set `HKM_KERNEL_HOME` to the kernel root for `hkm` to find it.

## Global kernel mode (development)

If you are working on the kernel itself, you can run `hkm` against your checkout:

```bash
git clone --recurse-submodules git@github.com:AlfaCode-Team/hkm-kernel.git
cd hkm-kernel
composer install
hkm --dev new ~/projects/shop    # use the dev kernel
hkm --dev run shop               # run a project against dev
```

The `--dev` flag tells `hkm` to use the development kernel checkout instead of the installed one. Set `HKM_DEV_HOME` to point to your checkout, or run `hkm-config set-dev-home <path>` once to persist it.

## Installing via Composer (library usage)

If you are using the kernel as a **PHP library** in an existing Composer project (not the common case), require it as a dependency:

```bash
composer require alfacode-team/php-service-platform
```

This gives you the kernel classes but not the `hkm` CLI. You will need to scaffold your project manually or use the CLI from an installed kernel.

## Upgrading

The launcher supports self-upgrades. Check for a new version:

```bash
hkm upgrade --check
```

If an upgrade is available, run:

```bash
hkm upgrade
```

This downloads and installs the latest release in place, replacing the current installation. Your projects and settings are untouched; they are stored separately in `~/.config/hkm/`.

On Homebrew:

```bash
brew upgrade hkm
```

On Linux, download the latest `.deb` and reinstall.

## After installation

1. **Verify the environment:**
   ```bash
   hkm doctor
   ```

2. **Create your first project:**
   ```bash
   hkm new ~/apps/shop --project=shop
   ```

3. **Run it locally:**
   ```bash
   hkm run shop
   ```

For detailed walkthrough, see [Quick Start](/guide/quick-start).

## Troubleshooting

**`hkm: command not found`**
- The kernel is installed but not on your `PATH`. Add it: `export PATH=$PATH:/path/to/hkm/bin`
- Or re-run the installer to add it to your shell profile.

**`hkm doctor` reports missing extensions**
- Install the missing PHP extension. On macOS with Homebrew: `brew install php@8.4 && brew install php-<extension>`
- Verify PHP is the right version: `php -v`

**`COMPOSER_HOME` or `APP_KEY` errors during `hkm install`**
- The bootstrapping process sets these. If you cloned a project from git and hit an error, run:
  ```bash
  hkm install .
  ```

**`Permission denied` on `~/.config/hkm/`**
- The directory was created by a previous install as a different user. Fix permissions:
  ```bash
  chmod u+rwx ~/.config/hkm
  ```

## Source

- [README.md — Install section](https://github.com/AlfaCode-Team/hkm-kernel/blob/main/README.md#install)
- [tools/docs/hkm-cli-usage.md](https://github.com/AlfaCode-Team/hkm-kernel/blob/main/tools/docs/hkm-cli-usage.md) — Complete CLI reference
- [HomebrewFormula/hkm.rb](https://github.com/AlfaCode-Team/hkm-kernel/blob/main/HomebrewFormula/hkm.rb) — Homebrew formula
