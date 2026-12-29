@echo off
setlocal
set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules"
title SyncDesk - Android USB
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0tool\install-android.ps1" %*
set "result=%errorlevel%"
if "%~1"=="" (
    if "%result%"=="0" (
        timeout /t 5 /nobreak >nul 2>&1
    ) else (
        pause
    )
)
exit /b %result%
