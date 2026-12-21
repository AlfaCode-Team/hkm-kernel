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
| `install.bat` | the zip | check PHP ≥ 8.4.1, fix `php.ini`, `composer install`, add `hkm` to the user PATH |
| `install-php-check.php` | both | turn on the required and optional extensions in `php.ini`; `--check` reports them; `--redis` downloads `php_redis.dll` |
| `INSTALL.txt` | the zip | the zip's how-to |
| `msi/Package.wxs`, `msi/HkmKernel.wixproj` | the `.msi` | the WiX 6.0.2 package |
| `msi/setup-runtime.ps1` | the `.msi` | download PHP + Composer, run `composer install`; `-Remove` undoes it |
| `msi/build-msi.ps1` | CI / you | build the `.msi` from a staged payload |
| `msi/License.rtf` | the `.msi` | the MIT licence page, made from `/LICENSE` |

## The `.msi`

It is a **per-user** package (`Scope="perUser"`) that installs into `%LOCALAPPDATA%\Programs\HKM`.
It is per-user because the kernel writes into its own folder (the project registry, and
`vendor\` at install time), and `hkm doctor` warns when it cannot. A per-machine install
under `Program Files` would make that folder read-only for the person using it.

The MSI cannot carry PHP, Composer or `vendor\`, so a deferred custom action runs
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
   Swoole and OpenSwoole are not offered: they don't build for native Windows.
4. downloads `composer.phar` into `composer\` and writes a `composer.bat` that runs it with
   that PHP
5. runs `composer install --no-dev --optimize-autoloader` in `hkm-kernel\`

Any failure exits 1 and the MSI rolls back. A rollback action, and an uninstall action that
does not run during an upgrade, call the script with `-Remove`. That deletes `php\`,
`composer\` and `vendor\` with `rd /s`, which does not follow the junctions Composer makes
into `modules\`. Everything is logged to `%TEMP%\hkm-kernel-setup.log`.

The MSI itself writes the environment through `<Environment>`, so uninstall removes exactly
these entries:

- user `PATH` += `HKM\`, `HKM\php`, `HKM\composer` (appended)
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

`build-msi.ps1` refuses a payload that already contains `vendor\`, `php\` or `composer\`.
Those would be shipped inside the MSI and then never removed by an uninstall.

In CI, the `build-windows-msi` job in `.github/workflows/release.yml` runs this on
`windows-2022` against the `windows-zip` artifact, and the release attaches the result.

### Test it

```powershell
msiexec /i dist\hkm-kernel-1.2.3-windows-x64.msi /qn /l*v install.log
# new terminal:
hkm doctor
msiexec /x dist\hkm-kernel-1.2.3-windows-x64.msi /qn
```

## `install.bat`

For people who manage PHP themselves. In the shipped file:

- it is shipped with **CRLF** endings: `bundle.sh` converts it, and `.gitattributes` keeps it
  CRLF in git. `cmd.exe` misparses labels and `( )` blocks in a file with bare LF endings.
- `call composer`: `composer` is `composer.bat`, and without `call` the script would end
  when Composer does.
- it pauses at the end only when started by double-click, detected from `%cmdcmdline%`.
- path variables are kept out of `( )` blocks, because a `)` in `Program Files (x86)` would
  close the block.
