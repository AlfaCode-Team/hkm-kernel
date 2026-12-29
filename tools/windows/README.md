# Windows installers

There are two ways to install the kernel on Windows. Both are built from the same payload:
the folder `tools/bundle.sh windows` stages at `dist/hkm-kernel-win/`.

```
hkm-kernel-win/
├── hkm.exe, hkm-config.exe     the launcher; finds hkm-kernel\ next to itself
├── INSTALL.txt                 the zip's how-to
└── hkm-kernel/
    ├── install.bat             the zip installer (CRLF endings)
    ├── install-php-check.php   turns on the PHP extensions
    └── src/, modules/, …       the kernel; vendor\ is NOT shipped
```

| File | Used by | Job |
|---|---|---|
| `install.bat` | the zip | check PHP ≥ 8.4.1, fix `php.ini`, fetch ppkg, `composer install`, add `hkm` to the user PATH |
| `install-php-check.php` | both | turn on the required and optional extensions in `php.ini`; `--check` reports them; `--redis` / `--swoole` download `php_redis.dll` / `php_swoole.dll` |
| `INSTALL.txt` | the zip | the zip's how-to |
| `msi/Package.wxs`, `msi/HkmKernel.wixproj` | the `.msi` | the WiX 6.0.2 package |
| `msi/setup-runtime.ps1` | the `.msi` | download PHP + ppkg + Composer, run `composer install`; `-Remove` undoes it |
| `msi/build-msi.ps1` | CI / you | build the `.msi` from a staged payload |
| `msi/License.rtf` | the `.msi` | the MIT licence page, made from `/LICENSE` |

## The `.msi`

It is a **dual-purpose** package (`Scope="perUserOrMachine"`). After the licence page it
asks who to install for:

| Choice | Folder | PATH / `HKM_PHP_BIN` | Admin | `hkm doctor` calls it |
|---|---|---|---|---|
| Just me (default) | `%LOCALAPPDATA%\Programs\HKM` | the user's | no | user |
| Everyone | `C:\Program Files\HKM` | the machine's | yes (UAC) | system |

Silently, `/qn` is "just me" and `ALLUSERS=1 /qn` (from an elevated terminal) is
"everyone". Both come from one directory tree: with `ALLUSERS=2` + `MSIINSTALLPERUSER=1`
Windows points `ProgramFiles64Folder` at `%LOCALAPPDATA%\Programs`. The scope page sets the
folder with `SetTargetPath`, because `CostFinalize` has already resolved it for the default
scope by the time the page shows. The per-user default is also what an upgrade from the
per-user-only MSIs (1.22.5 and older) finds and replaces.

"Just me" is the default because the kernel folder stays writable for its user. With
"everyone" it is read-only for normal users, the same as a root-owned `/opt` install on
Linux: each user should run `hkm-config check` once, so their project list lives in their
own `%LOCALAPPDATA%\HKM\data`.

The MSI cannot carry PHP, ppkg, Composer or `vendor\`, so a deferred custom action runs
`setup-runtime.ps1` after `InstallFiles`. That script:

1. downloads the latest PHP 8.4 x64 NTS zip from windows.php.net into `php\`. It skips the
   download if a PHP ≥ 8.4.1 is already there, so upgrades don't fetch it again. Passing
   `HKM_PHP_ZIP=<path or URL>` uses that zip instead.
2. installs the VC++ 2015–2022 runtime if `php.exe` fails with "DLL not found". This shows
   a UAC prompt.
3. runs `install-php-check.php`, which creates `php\php.ini` from `php.ini-production` and
   turns on the required extensions and the optional ones the zip ships (gd, intl, sodium,
   `zend_extension=opcache`). It then runs again with `--check` in a new process. A third
   run, `--redis`, downloads `php_redis.dll` for this PHP (version, NTS/TS, compiler, x64)
   from `downloads.php.net/~windows/pecl/releases/redis/`. It takes the newest stable
   release, loads it in a fresh process to prove it works, and backs it out if it doesn't.
   This step never fails the install. Set `HKM_SKIP_REDIS=1` to skip it.
   A fourth, `--swoole`, does the same for `php_swoole.dll` (`HKM_SKIP_SWOOLE=1` skips it),
   and copies the other DLLs in that zip (`brotlienc.dll`) next to `php.exe`, where Windows
   looks for them. Swoole builds for native Windows since 6.x, but that build has only the
   coroutine server (`Swoole\Coroutine\Http\Server`), not the multi-process
   `Swoole\Http\Server`. `app/swoole/index.php` falls back to the coroutine server when
   the multi-process one is missing: one process, one kernel.
   OpenSwoole has no Windows build at all.
4. downloads `ppkg.exe` into `ppkg\` — the version pinned in `hkm-kernel\.ppkg-version`,
   verified against the release's `SHA256SUMS` before it is unpacked, and refused outright
   on a mismatch. It is here for the read-only package commands, and so that `hkm ppkg` is
   the build this kernel was tested against
5. downloads `composer.phar` into `composer\` with a `composer.bat` that runs it with the
   private PHP, and runs `composer install --no-dev --optimize-autoloader` in `hkm-kernel\`.
   **The resolve is Composer's on Windows, and only on Windows.** ppkg's install path is
   implemented for Windows, but has never been EXECUTED there — ppkg's own `compat` finding
   says so and says to use Composer for `install` and `update` on this machine. That also
   means the `composer.phar` bootstrap still needs `ext-zip` and `ext-openssl`, which is why
   step 2 configures `php.ini` first

Any failure exits 1 and the MSI rolls back. A rollback action, and an uninstall action that
does not run during an upgrade, call the script with `-Remove`. That deletes `php\`,
`ppkg\`, `composer\` and `vendor\` with `rd /s`, which does not follow the junctions a path repository makes
into `modules\`. Everything is logged to `%TEMP%\hkm-kernel-setup.log`.

Every custom action comes twice, conditioned on the scope: impersonated (as the person
installing) for "just me", and `Impersonate="no"` (as LocalSystem, the only account that can
write to Program Files) for "everyone". A per-machine install therefore logs to
`C:\Windows\Temp\hkm-kernel-setup.log`.

The MSI itself writes the environment through `<Environment>`, so uninstall removes exactly
these entries:

- `PATH` += `HKM\`, `HKM\php`, `HKM\ppkg`, `HKM\composer` (appended): the user's PATH for "just me",
  the machine's for "everyone" (two components, exactly one of which installs)
- `HKM_PHP_BIN` = `HKM\php\php.exe`. The launcher prefers it over `php` on PATH, and the
  machine PATH comes before the user one.

`projects\projects.json` and `platform.json` are installed `NeverOverwrite` + `Permanent`.
They are user data, the same as the `.deb`'s conffiles.

Keep the custom-action command lines under 255 characters, or ICE03 fails the build.

### Build it

On Windows, with the .NET SDK (WiX is restored from NuGet):

```powershell
# from a bundle staged by tools/bundle.sh windows (or the release zip, extracted):
.\tools\windows\msi\build-msi.ps1 -Version 1.2.3 -Payload dist\hkm-kernel-win
# → dist\hkm-kernel-1.2.3-windows-x64.msi
```

`build-msi.ps1` refuses a payload that already contains `vendor\`, `php\`, `composer\` or `ppkg\`.
Those would be shipped inside the MSI and then never removed by an uninstall.

In CI, the `build-windows-msi` job in `.github/workflows/release.yml` runs this on
`windows-2022` against the `windows-zip` artifact, and the release attaches the result.
On every pull request, `ci.yml`'s `Windows MSI (build + install)` job builds it the same way
and runs `.github/scripts/msi-scope-test.ps1` once per scope: install, check the folder,
PATH, `HKM_PHP_BIN`, `hkm doctor` and the extensions, uninstall, check nothing is left.

### Test it

```powershell
msiexec /i dist\hkm-kernel-1.2.3-windows-x64.msi /qn /l*v install.log
# new terminal:
hkm doctor
msiexec /x dist\hkm-kernel-1.2.3-windows-x64.msi /qn

# or the CI check, for one scope ("machine" needs an elevated terminal):
$env:RUNNER_TEMP = $env:TEMP
.\.github\scripts\msi-scope-test.ps1 -Msi dist\hkm-kernel-1.2.3-windows-x64.msi -Scope user
```

## `install.bat`

For people who manage PHP themselves. In the shipped file:

- it is shipped with **CRLF** endings: `bundle.sh` converts it, and `.gitattributes` keeps it
  CRLF in git. `cmd.exe` misparses labels and `( )` blocks in a file with bare LF endings.
- `call %PPKG_EXE%`: the launcher may be a `.bat` shim, and without `call` the script
  would end when it does.
- it pauses at the end only when started by double-click, detected from `%cmdcmdline%`.
- path variables are kept out of `( )` blocks, because a `)` in `Program Files (x86)` would
  close the block.
