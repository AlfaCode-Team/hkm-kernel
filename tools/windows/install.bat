@echo off
setlocal EnableExtensions
REM ---------------------------------------------------------------------------
REM HKM kernel - Windows install.
REM
REM   install.bat              check PHP, install the PHP dependencies, put hkm on PATH
REM   install.bat --no-path    the same, without touching PATH
REM
REM vendor\ is not shipped in the zip: Composer resolves it here, against the PHP
REM this machine actually runs. Shipped by tools/bundle.sh with CRLF line endings;
REM cmd.exe misreads a batch file with bare LF endings.
REM ---------------------------------------------------------------------------

cd /d "%~dp0"
set "KERNEL=%CD%"
for %%I in ("%KERNEL%\..") do set "LAUNCHER_DIR=%%~fI"

REM Started by double-click? Then the window closes on exit: pause first, so
REM the result (or the error) can be read.
set "PAUSE_AT_END="
set "CMDLINE=%cmdcmdline:"=%"
if /i not "%CMDLINE:install.bat=%"=="%CMDLINE%" set "PAUSE_AT_END=1"

set "ADD_PATH=1"
if /i "%~1"=="--no-path" set "ADD_PATH="

echo.
echo  HKM kernel - Windows install
echo  kernel: %KERNEL%
echo.

REM --- 1. PHP ------------------------------------------------------------------
echo [1/4] Checking PHP...
where php >nul 2>nul
if errorlevel 1 goto :no_php
php -r "exit(version_compare(PHP_VERSION, '8.4.1', '>=') ? 0 : 1);"
if errorlevel 1 goto :old_php
for /f "delims=" %%V in ('php -r "echo PHP_VERSION;"') do echo       PHP %%V

REM --- 2. extensions -----------------------------------------------------------
REM The first run enables what is missing in php.ini (creating php.ini when PHP
REM runs without one, as a fresh PHP zip does): the required extensions plus the
REM optional ones the zip ships (gd, intl, sodium, opcache). The second, in a NEW
REM php process so the edited php.ini is what it loads, only checks. The last
REM two download php_redis.dll and php_swoole.dll built for this PHP; they are
REM optional and never fail here.
echo [2/4] Checking PHP extensions...
php "%KERNEL%\install-php-check.php"
if errorlevel 1 goto :failed
php "%KERNEL%\install-php-check.php" --check
if errorlevel 1 goto :failed
php "%KERNEL%\install-php-check.php" --redis
php "%KERNEL%\install-php-check.php" --swoole

REM --- 3. Composer -------------------------------------------------------------
echo [3/4] Installing PHP dependencies with Composer (this can take a few minutes)...
set "COMPOSER_ALLOW_SUPERUSER=1"
where composer >nul 2>nul
if errorlevel 1 goto :composer_phar
REM composer is composer.bat on Windows: without CALL this script would end
REM the moment Composer does.
call composer install --no-dev --optimize-autoloader --no-interaction --prefer-dist
if errorlevel 1 goto :composer_failed
goto :composer_done

:composer_phar
if exist composer.phar goto :composer_phar_run
echo       Composer not found - downloading composer.phar...
php -r "copy('https://getcomposer.org/installer', 'composer-setup.php') or exit(1);"
if errorlevel 1 goto :composer_download_failed
php composer-setup.php --quiet
set "SETUP_RC=%errorlevel%"
del composer-setup.php >nul 2>nul
if not "%SETUP_RC%"=="0" goto :composer_download_failed
:composer_phar_run
php composer.phar install --no-dev --optimize-autoloader --no-interaction --prefer-dist
if errorlevel 1 goto :composer_failed

:composer_done
if not exist "vendor\autoload.php" goto :composer_failed

REM --- 4. PATH -----------------------------------------------------------------
echo [4/4] Putting hkm on your PATH...
if not defined ADD_PATH (
  echo       skipped ^(--no-path^)
  goto :done
)
if not exist "%LAUNCHER_DIR%\hkm.exe" (
  echo       hkm.exe is not next to this folder - add its folder to PATH yourself.
  goto :done
)
REM Through PowerShell, not setx: setx cuts PATH at 1024 characters and would
REM fold the machine PATH into the user one. The folder goes in through an
REM environment variable so no quoting can break on it.
set "HKM_DIR=%LAUNCHER_DIR%"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$d = $env:HKM_DIR; $p = [Environment]::GetEnvironmentVariable('Path', 'User'); if (-not $p) { $p = '' }; if (($p -split ';' | ForEach-Object { $_.TrimEnd('\') }) -contains $d.TrimEnd('\')) { Write-Host '      already on PATH' } else { [Environment]::SetEnvironmentVariable('Path', (($p.TrimEnd(';') + ';' + $d).TrimStart(';')), 'User'); Write-Host ('      added ' + $d) }"
if errorlevel 1 echo       Could not update PATH - add "%LAUNCHER_DIR%" to PATH yourself.

:done
echo.
echo  Done. Open a NEW terminal ^(so it sees the new PATH^) and run:
echo      hkm doctor
echo.
set "RC=0"
goto :end

REM --- failures ----------------------------------------------------------------
:no_php
echo.
echo  ERROR: php was not found on PATH. The kernel needs PHP 8.4.1 or newer.
echo.
echo  Install it one of these ways, then open a NEW terminal and run install.bat again:
echo    a^) Download "VS17 x64 Non Thread Safe" PHP 8.4 zip from
echo       https://windows.php.net/download/  - extract it to C:\php
echo       and add C:\php to your PATH.
echo    b^) choco install php            ^(Chocolatey^)
echo    c^) winget install PHP.PHP.8.4   ^(winget^)
echo.
echo  install.bat creates php.ini and turns on the extensions it needs by itself.
goto :error_end

:old_php
echo.
for /f "delims=" %%V in ('php -r "echo PHP_VERSION;"') do echo  ERROR: this php is %%V - the kernel needs PHP 8.4.1 or newer.
for /f "delims=" %%P in ('where php') do echo         found at %%P
echo  Install PHP 8.4 and put it first on PATH, then run install.bat again.
goto :error_end

:composer_download_failed
echo.
echo  ERROR: could not download Composer. Check the internet connection (and any
echo  proxy), or install Composer from https://getcomposer.org/download/ and run
echo  install.bat again.
goto :error_end

:composer_failed
echo.
echo  ERROR: Composer did not finish installing the dependencies. Read the Composer
echo  output above, fix the cause, and run install.bat again.
goto :error_end

:failed
echo.
echo  Fix the PHP problem above, then run install.bat again.
goto :error_end

:error_end
set "RC=1"

:end
if defined PAUSE_AT_END pause
exit /b %RC%
