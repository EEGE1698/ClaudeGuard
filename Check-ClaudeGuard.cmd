@echo off
rem ClaudeGuard - check, fix and re-check. Double-click this file.
rem Extra arguments given to this file are passed on to the PowerShell script.
setlocal
set "PSEXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if defined PROCESSOR_ARCHITEW6432 set "PSEXE=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%~dp0guard.ps1" (
  echo.
  echo [ClaudeGuard] guard.ps1 was not found next to this file.
  echo Extract the WHOLE zip first ^(right-click the zip, Extract All^), then run this file from the extracted folder.
  echo.
  pause
  exit /b 1
)
set "OLDCP="
for /f "tokens=2 delims=:" %%a in ('chcp') do set "OLDCP=%%a"
chcp 65001 >nul 2>&1
"%PSEXE%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0guard.ps1" -Mode Check -Fix %*
set "RC=%ERRORLEVEL%"
if defined OLDCP chcp %OLDCP% >nul 2>&1
echo.
if not defined CLAUDEGUARD_NOPAUSE pause
exit /b %RC%
