@echo off
rem ClaudeGuard - uninstaller. Double-click this file.
rem Extra arguments given to this file are passed on to uninstall.ps1 ^(for example -Purge^).
setlocal
set "PSEXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if defined PROCESSOR_ARCHITEW6432 set "PSEXE=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%~dp0uninstall.ps1" (
  echo.
  echo [ClaudeGuard] uninstall.ps1 was not found next to this file.
  echo.
  pause
  exit /b 1
)
chcp 65001 >nul 2>&1
rem The last line is one line on purpose: with -Purge this file is deleted while running, so cmd must not read further lines.
"%PSEXE%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0uninstall.ps1" %* & echo. & pause & exit /b 0
