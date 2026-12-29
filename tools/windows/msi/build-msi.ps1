<#
  Build the HKM kernel .msi from the folder tools/bundle.sh stages for Windows.

    ./tools/bundle.sh windows                       # (Linux/CI) → dist/hkm-kernel-win
    pwsh tools/windows/msi/build-msi.ps1 -Version 1.23.0
        → dist/hkm-kernel-1.23.0-windows-x64.msi

  Needs Windows and the .NET SDK (WiX comes in as a NuGet package).
#>
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$Payload = '',
    [string]$OutDir = ''
)
$ErrorActionPreference = 'Stop'

$here = $PSScriptRoot
$root = (Resolve-Path (Join-Path $here '..\..\..')).Path
if (-not $Payload) { $Payload = Join-Path $root 'dist\hkm-kernel-win' }
if (-not $OutDir) { $OutDir = Join-Path $root 'dist' }
$Payload = (Resolve-Path $Payload).Path

foreach ($f in 'hkm.exe', 'hkm-config.exe', 'hkm-kernel\composer.json', 'hkm-kernel\install-php-check.php',
                'hkm-kernel\.ppkg-version') {
    if (-not (Test-Path (Join-Path $Payload $f))) { throw "payload $Payload has no $f - run tools/bundle.sh windows first" }
}
# The payload must be the clean bundle: a vendor\ or php.ini from a test run
# would be shipped, and then never removed by an uninstall. composer.phar and
# composer\ stay on this list even though nothing fetches them any more - a
# payload staged from an older tree can still hold them, and shipping one would
# put an unmanaged Composer inside the install folder.
foreach ($f in 'hkm-kernel\vendor', 'hkm-kernel\composer.phar', 'php', 'composer', 'ppkg') {
    if (Test-Path (Join-Path $Payload $f)) { throw "payload holds $f - build from a freshly staged bundle" }
}

# An MSI version is three numbers, each at most 255.65535.65535.
$v = ($Version.TrimStart('v') -split '[-+]')[0]
if ($v -notmatch '^\d+\.\d+\.\d+$') { throw "version '$Version' is not a.b.c" }

$obj = Join-Path $env:TEMP ("hkm-msi-" + [Guid]::NewGuid().ToString('N'))
dotnet build (Join-Path $here 'HkmKernel.wixproj') -c Release `
    -p:PayloadDir="$Payload" -p:Version=$v -p:OutputPath="$obj\" -p:BaseIntermediateOutputPath="$obj\obj\"
if ($LASTEXITCODE -ne 0) { throw "WiX build failed" }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$msi = Get-ChildItem -Path $obj -Filter *.msi -Recurse | Select-Object -First 1
if (-not $msi) { throw "the build produced no .msi under $obj" }
$dest = Join-Path $OutDir "hkm-kernel-$v-windows-x64.msi"
Copy-Item $msi.FullName $dest -Force
Remove-Item -Recurse -Force $obj -ErrorAction SilentlyContinue
Write-Host "wrote $dest"
