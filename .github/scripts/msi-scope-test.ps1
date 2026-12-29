<#
  CI: install the hkm-kernel .msi in one scope, prove it works, uninstall it.

    msi-scope-test.ps1 -Msi <path> -Scope user      the default ("just me")
    msi-scope-test.ps1 -Msi <path> -Scope machine   ALLUSERS=1 ("everyone"; needs admin)

  Checks that the files, PATH and HKM_PHP_BIN landed in that scope's places
  and nowhere else, that `hkm --version` and `hkm doctor` pass, that every
  extension the installer turns on is loaded, and that the uninstall takes the
  downloaded runtime (php\, ppkg\, composer\, vendor\) away again.
#>
param(
    [Parameter(Mandatory = $true)][string]$Msi,
    [Parameter(Mandatory = $true)][ValidateSet('user', 'machine')][string]$Scope
)
$ErrorActionPreference = 'Stop'

$machine = $Scope -eq 'machine'
$dir = if ($machine) { Join-Path $env:ProgramW6432 'HKM' } else { Join-Path $env:LOCALAPPDATA 'Programs\HKM' }
$other = if ($machine) { Join-Path $env:LOCALAPPDATA 'Programs\HKM' } else { Join-Path $env:ProgramW6432 'HKM' }
$target = if ($machine) { 'Machine' } else { 'User' }
# A per-machine install runs its setup as LocalSystem, whose %TEMP% is C:\Windows\Temp.
$setupLog = if ($machine) { Join-Path $env:windir 'Temp\hkm-kernel-setup.log' } else { Join-Path $env:TEMP 'hkm-kernel-setup.log' }
$props = if ($machine) { 'ALLUSERS=1' } else { '' }

function Invoke-Msi([string]$verb, [string]$log) {
    $msiArgs = "$verb `"$Msi`" $props /qn /l*v `"$env:RUNNER_TEMP\$log`""
    $p = Start-Process msiexec.exe -ArgumentList $msiArgs -Wait -PassThru
    return $p.ExitCode
}

Write-Host "== install ($Scope) into $dir"
$rc = Invoke-Msi '/i' "msi-install-$Scope.log"
if (Test-Path $setupLog) {
    Get-Content $setupLog
    Copy-Item $setupLog (Join-Path $env:RUNNER_TEMP "hkm-kernel-setup-$Scope.log") -Force
}
if ($rc -ne 0) { throw "msiexec /i exited $rc" }

if (-not (Test-Path (Join-Path $dir 'hkm.exe'))) { throw "no hkm.exe in $dir" }
if (Test-Path (Join-Path $other 'hkm.exe')) { throw "a $Scope install also wrote to $other" }

$path = [Environment]::GetEnvironmentVariable('Path', $target)
if ($path -notlike "*$dir*") { throw "$dir is not on the $target PATH: $path" }
$phpBin = [Environment]::GetEnvironmentVariable('HKM_PHP_BIN', $target)
if ($phpBin -ne (Join-Path $dir 'php\php.exe')) { throw "HKM_PHP_BIN ($target) is '$phpBin'" }

# What a new terminal would see.
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
$env:HKM_PHP_BIN = $phpBin

& (Join-Path $dir 'hkm.exe') --version
if ($LASTEXITCODE -ne 0) { throw "hkm --version exited $LASTEXITCODE" }
& (Join-Path $dir 'hkm.exe') doctor
if ($LASTEXITCODE -ne 0) { throw "hkm doctor exited $LASTEXITCODE" }

$probe = Join-Path $env:RUNNER_TEMP 'ext-probe.php'
Set-Content -Path $probe -Encoding ascii -Value @'
<?php
$missing = [];
foreach (['openssl', 'curl', 'mbstring', 'fileinfo', 'zip', 'gd', 'intl', 'sodium', 'redis', 'swoole'] as $e) {
    if (!extension_loaded($e)) { $missing[] = $e; }
}
if (!function_exists('opcache_get_status')) { $missing[] = 'opcache'; }
if ($missing) { fwrite(STDERR, 'not loaded: ' . implode(', ', $missing) . "\n"); exit(1); }
echo "all extensions loaded (swoole " . phpversion('swoole') . ", redis " . phpversion('redis') . ")\n";
'@
& $phpBin $probe
if ($LASTEXITCODE -ne 0) { throw "an extension the installer turns on is not loaded" }

Write-Host "== uninstall ($Scope)"
$rc = Invoke-Msi '/x' "msi-uninstall-$Scope.log"
if ($rc -ne 0) { throw "msiexec /x exited $rc" }
foreach ($left in 'php', 'ppkg', 'composer', 'hkm.exe', 'hkm-kernel\vendor') {
    if (Test-Path (Join-Path $dir $left)) { throw "uninstall left $left behind in $dir" }
}
if ([Environment]::GetEnvironmentVariable('Path', $target) -like "*$dir*") { throw "uninstall left $dir on the $target PATH" }
Write-Host "== $Scope install: OK"
