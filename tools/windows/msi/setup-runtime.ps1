<#
  HKM kernel MSI - the runtime the installer cannot carry itself.

  Run by HkmKernel.msi after it has copied hkm.exe and hkm-kernel\ into place:

    setup-runtime.ps1 -Dir <install folder>            download PHP + ppkg,
                                                        install vendor\
    setup-runtime.ps1 -Dir <install folder> -Remove    delete what the line above
                                                        downloaded (uninstall/rollback)

  Optional, for machines without internet (msiexec ... HKM_PHP_ZIP=C:\x\php.zip):
    -Zip <path or URL>   a PHP 8.4 x64 NTS zip to use instead of windows.php.net

  WHAT GOES WHERE (all inside the install folder, so the MSI owns its removal):
    php\        a private PHP 8.4, its php.ini made by install-php-check.php
    ppkg\       ppkg.exe, the package manager that builds vendor\
    hkm-kernel\vendor\   ppkg install --no-dev

  ppkg replaces Composer here. composer.json and composer.lock are unchanged -
  ppkg reads Composer's own manifest and lock - so this swaps the program, not
  the format. ppkg.exe is native and needs no PHP of its own, so unlike the
  composer.phar it replaced it does not depend on the private PHP above having
  ext-zip and ext-openssl switched on before it can run.

  The MSI itself puts the install folder, php\ and ppkg\ on the user PATH
  and sets HKM_PHP_BIN to php\php.exe, so `hkm` uses this PHP even when an older
  one comes first on PATH.

  A log of every run is kept at %TEMP%\hkm-kernel-setup.log: if the install
  rolls back, that file says why.
#>
param(
    [Parameter(Mandatory = $true)][Alias('D')][string]$Dir,
    [Alias('Z')][string]$Zip = '',
    [Alias('R')][switch]$Remove
)

# Not 'Stop': under PowerShell 5.1 a native program's stderr (ppkg writes its
# progress there) becomes an error record once our own output is captured,
# and 'Stop' would abort on the first progress line. Failures are checked by
# exit code instead.
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is many times slower with it
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$PhpUrl = 'https://windows.php.net/downloads/releases/latest/php-8.4-nts-Win32-vs17-x64-latest.zip'
$VcRedistUrl = 'https://aka.ms/vs/17/release/vc_redist.x64.exe'

# ppkg is pinned, not 'latest': the kernel is tested against one build of its
# package manager, and a silently newer one could resolve a different vendor
# tree on a machine nobody is watching. The pin ships in the payload as
# hkm-kernel\.ppkg-version (from tools/.ppkg-version), so CI and an installed
# machine cannot drift apart.
$PpkgRepo = if ($env:HKM_PPKG_REPO) { $env:HKM_PPKG_REPO } else { 'AlfaCode-Team/hkm-ppkg' }

# The MSI passes "[INSTALLFOLDER]." - a bare trailing backslash before the
# closing quote would escape it. GetFullPath folds the "\." away.
$Dir = [IO.Path]::GetFullPath($Dir.Trim('"'))
$Kernel = Join-Path $Dir 'hkm-kernel'
$PhpDir = Join-Path $Dir 'php'
$PpkgDir = Join-Path $Dir 'ppkg'
$Php = Join-Path $PhpDir 'php.exe'
$Log = Join-Path $env:TEMP 'hkm-kernel-setup.log'

function Say([string]$m) {
    $line = "hkm-setup: $m"
    Write-Host $line
    Add-Content -Path $Log -Value ("{0:u} {1}" -f (Get-Date), $line) -ErrorAction SilentlyContinue
}

function Fail([string]$m) {
    Say "ERROR: $m"
    Say "full log: $Log"
    # Keep the window up long enough to be read when a person is watching.
    if ([Environment]::UserInteractive) { Start-Sleep -Seconds 15 }
    exit 1
}

# rd /s does not walk into junctions - a path repository is linked into vendor\
# with a junction, and Remove-Item -Recurse on PowerShell 5.1 would follow it
# and delete the module sources it points at.
function Remove-Tree([string]$path) {
    if (Test-Path -LiteralPath $path) { cmd /c "rd /s /q `"$path`"" | Out-Null }
}

function Get-File([string]$from, [string]$to) {
    if (Test-Path -LiteralPath $from) { Copy-Item -LiteralPath $from -Destination $to -Force; return }
    Say "downloading $from"
    try {
        Invoke-WebRequest -Uri $from -OutFile $to -UseBasicParsing -ErrorAction Stop
    } catch {
        Fail "could not download $from - $($_.Exception.Message). Check the internet connection or proxy; offline, pass HKM_PHP_ZIP=<path to a PHP 8.4 x64 NTS zip> to msiexec."
    }
}

function Test-PhpOk {
    if (-not (Test-Path -LiteralPath $Php)) { return $false }
    & $Php -r "exit(version_compare(PHP_VERSION,'8.4.1','>=')?0:1);" 2>$null
    return ($LASTEXITCODE -eq 0)
}

# ── uninstall / rollback ────────────────────────────────────────────────────
if ($Remove) {
    Say "removing the downloaded runtime from $Dir"
    Remove-Tree (Join-Path $Kernel 'vendor')
    # composer.phar and composer\ are still removed: upgrading from a release
    # that used the Composer bootstrap leaves both behind, and this script is
    # what the old version's uninstall runs.
    Remove-Item -LiteralPath (Join-Path $Kernel 'composer.phar') -Force -ErrorAction SilentlyContinue
    Remove-Tree (Join-Path $Dir 'composer')
    Remove-Tree $PpkgDir
    Remove-Tree $PhpDir
    exit 0
}

Say "install folder $Dir"
if (-not (Test-Path -LiteralPath (Join-Path $Kernel 'composer.json'))) { Fail "no kernel at $Kernel" }
$tmp = Join-Path $env:TEMP ("hkm-setup-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

try {
    # ── 1. PHP ──────────────────────────────────────────────────────────────
    # Kept across upgrades (the old version's uninstall leaves it when an
    # upgrade is what removes it), so only fetched when missing or too old.
    if (Test-PhpOk) {
        Say "PHP already present: $Php"
    } else {
        $src = if ($Zip) { $Zip } else { $PhpUrl }
        $zipFile = Join-Path $tmp 'php.zip'
        Get-File $src $zipFile
        Say "unpacking PHP into $PhpDir"
        Remove-Tree $PhpDir
        try {
            Expand-Archive -LiteralPath $zipFile -DestinationPath $PhpDir -Force -ErrorAction Stop
        } catch {
            Fail "could not unpack $src - $($_.Exception.Message)"
        }
        if (-not (Test-Path -LiteralPath $Php)) { Fail "$src holds no php.exe at its top level - is it the PHP x64 NTS zip?" }
    }

    # PHP's vs17 build needs the Visual C++ 2015-2022 runtime. Without it
    # php.exe cannot even start: STATUS_DLL_NOT_FOUND.
    & $Php -v 2>$null | Out-Null
    if ($LASTEXITCODE -eq -1073741515 -or $LASTEXITCODE -eq -1073741701) {
        Say "PHP needs the Microsoft Visual C++ runtime - installing it (Windows will ask for permission)"
        $vc = Join-Path $tmp 'vc_redist.x64.exe'
        Get-File $VcRedistUrl $vc
        try {
            $p = Start-Process -FilePath $vc -ArgumentList '/install', '/quiet', '/norestart' -Verb RunAs -Wait -PassThru -ErrorAction Stop
            # 1638: a newer one is already there. 3010: installed, reboot later.
            if ($p.ExitCode -notin 0, 1638, 3010) { Fail "the Visual C++ runtime installer exited with $($p.ExitCode)" }
        } catch {
            Fail "the Visual C++ runtime was not installed ($($_.Exception.Message)). Install it from $VcRedistUrl and run this installer again."
        }
    }
    if (-not (Test-PhpOk)) { Fail "$Php does not run, or is older than 8.4.1" }
    Say ("PHP " + (& $Php -r 'echo PHP_VERSION;'))

    # ── 2. php.ini and the extensions the kernel needs ─────────────────────
    $check = Join-Path $Kernel 'install-php-check.php'
    & $Php $check
    if ($LASTEXITCODE -ne 0) { Fail "could not configure php.ini (see above)" }
    & $Php $check --check     # a new process, so it loads the php.ini just written
    if ($LASTEXITCODE -ne 0) { Fail "PHP extensions are still missing (see above)" }
    # Optional: php_redis.dll and php_swoole.dll for this PHP from PHP's
    # Windows PECL builds. Need the openssl/zip the first run turned on, hence
    # their own processes; a failure is reported and the install carries on.
    & $Php $check --redis
    & $Php $check --swoole

    # ── 3. ppkg ─────────────────────────────────────────────────────────────
    $pinFile = Join-Path $Kernel '.ppkg-version'
    if (-not (Test-Path -LiteralPath $pinFile)) { Fail "no .ppkg-version in $Kernel - this payload was built without the ppkg pin" }
    $ppkgVer = (Get-Content -LiteralPath $pinFile -Raw).Trim()
    if (-not $ppkgVer) { Fail "$pinFile is empty" }

    New-Item -ItemType Directory -Path $PpkgDir -Force | Out-Null
    $ppkg = Join-Path $PpkgDir 'ppkg.exe'
    if (-not (Test-Path -LiteralPath $ppkg)) {
        $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'aarch64' } else { 'x86_64' }
        $zipName = "ppkg-windows-$arch.zip"
        $base = "https://github.com/$PpkgRepo/releases/download/v$ppkgVer"
        $zipPath = Join-Path $tmp $zipName
        $sumPath = Join-Path $tmp 'SHA256SUMS'
        Get-File "$base/$zipName" $zipPath
        Get-File "$base/SHA256SUMS" $sumPath

        # Verify BEFORE extracting. ppkg is the process that then writes every
        # other dependency into vendor\, so an unverified copy is not used and
        # there is no fallback to one.
        $want = $null
        foreach ($line in Get-Content -LiteralPath $sumPath) {
            $parts = $line -split '\s+', 2
            if ($parts.Count -eq 2 -and $parts[1].TrimStart('*') -eq $zipName) { $want = $parts[0].Trim() }
        }
        if (-not $want) { Fail "$zipName is not listed in SHA256SUMS for ppkg v$ppkgVer" }
        $got = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash
        if ($want -ne $got) { Fail "ppkg checksum mismatch - expected $want, got $got. Nothing was extracted." }
        Say "ppkg v$ppkgVer checksum ok"

        $unpack = Join-Path $tmp 'ppkg-dist'
        try {
            Expand-Archive -LiteralPath $zipPath -DestinationPath $unpack -Force -ErrorAction Stop
        } catch {
            Fail "could not unpack $zipName - $($_.Exception.Message)"
        }
        $found = Get-ChildItem -LiteralPath $unpack -Recurse -Filter 'ppkg.exe' | Select-Object -First 1
        if (-not $found) { Fail "$zipName holds no ppkg.exe" }
        Copy-Item -LiteralPath $found.FullName -Destination $ppkg -Force
    }
    & $ppkg --version 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { Fail "$ppkg does not run" }

    # ── 4. The kernel's PHP dependencies ───────────────────────────────────
    Say "installing the kernel's PHP dependencies (a few minutes on a first install)"
    # COMPOSER_ALLOW_SUPERUSER and COMPOSER_NO_INTERACTION are NOT set: ppkg
    # reads neither (verified against its source). It does not refuse to run
    # elevated, and --no-interaction below is the explicit form.
    & $ppkg install --no-dev --optimize-autoloader --no-interaction --prefer-dist --no-progress --working-dir $Kernel
    if ($LASTEXITCODE -ne 0) { Fail "ppkg install failed with exit code $LASTEXITCODE (see above)" }
    if (-not (Test-Path -LiteralPath (Join-Path $Kernel 'vendor\autoload.php'))) { Fail "ppkg finished but vendor\autoload.php is missing" }

    Say "done - open a new terminal and run: hkm doctor"
    exit 0
} finally {
    Remove-Tree $tmp
}
