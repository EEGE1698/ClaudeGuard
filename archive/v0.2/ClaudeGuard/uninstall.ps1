#Requires -Version 5.1
<#
.SYNOPSIS
  移除 ClaudeGuard。
.DESCRIPTION
  先優雅停止 RC 伺服器，再移除所有 ClaudeGuard-* 排程工作、開始功能表捷徑與提權小幫手。
  預設保留 %LOCALAPPDATA%\ClaudeGuard（設定、紀錄、快照）；加 -Purge 一併刪除。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
  powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -Purge
#>
[CmdletBinding()]
param(
    [switch]$Purge,
    [switch]$ElevatedPart
)
$ErrorActionPreference = 'Stop'
$guardHome = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
$pf = Join-Path $env:ProgramFiles 'ClaudeGuard'

if ($ElevatedPart) {
    Unregister-ScheduledTask -TaskName 'ClaudeGuard-Elevated' -Confirm:$false -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $pf) { Remove-Item -LiteralPath $pf -Recurse -Force -ErrorAction SilentlyContinue }
    exit 0
}

if ($PSVersionTable.PSEdition -eq 'Core') {
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    if ($Purge) { $a += '-Purge' }
    & $ps @a
    exit $LASTEXITCODE
}

Write-Host '== 移除 ClaudeGuard ==' -ForegroundColor Cyan

# 1. 先停排程，避免移除途中又被拉起
foreach ($t in @(Get-ScheduledTask -TaskName 'ClaudeGuard-*' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -notlike 'ClaudeGuard-RC-*' -and $_.TaskName -ne 'ClaudeGuard-Elevated' })) {
    Disable-ScheduledTask -TaskName $t.TaskName -ErrorAction SilentlyContinue | Out-Null
}

# 2. 優雅停止 RC 伺服器（監督程式看到 .stop 會送 Ctrl+C，會話不封存）
$rcDir = Join-Path $guardHome 'rc'
$supervisors = @()
foreach ($run in @(Get-ChildItem -LiteralPath $rcDir -Filter '*.run' -ErrorAction SilentlyContinue)) {
    $stop = [IO.Path]::ChangeExtension($run.FullName, '.stop')
    New-Item -ItemType File -Path $stop -Force | Out-Null
    foreach ($line in [IO.File]::ReadAllLines($run.FullName)) {
        if ($line -match '^supervisor=(\d+)$') { $supervisors += [int]$Matches[1] }
    }
}
if ($supervisors.Count -gt 0) {
    Write-Host '停止 RC 伺服器中（最多 45 秒）...'
    $until = (Get-Date).AddSeconds(45)
    while ((Get-Date) -lt $until) {
        $alive = @($supervisors | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
        if ($alive.Count -eq 0) { break }
        Start-Sleep -Seconds 1
    }
}

# 3. 移除排程工作（提權工作由提權部分處理）
foreach ($t in @(Get-ScheduledTask -TaskName 'ClaudeGuard-*' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -ne 'ClaudeGuard-Elevated' })) {
    Stop-ScheduledTask -TaskName $t.TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "已移除排程工作 $($t.TaskName)"
}

# 4. 捷徑
$menu = Join-Path ([Environment]::GetFolderPath('Programs')) 'ClaudeGuard'
if (Test-Path -LiteralPath $menu) { Remove-Item -LiteralPath $menu -Recurse -Force -ErrorAction SilentlyContinue; Write-Host '已移除開始功能表捷徑' }

# 5. 提權小幫手（需要系統管理員確認）
if ((Get-ScheduledTask -TaskName 'ClaudeGuard-Elevated' -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $pf)) {
    Write-Host '移除提權小幫手（會跳出系統管理員確認）...'
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    try {
        Start-Process -FilePath $ps -Verb RunAs -Wait -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -ElevatedPart' -f $PSCommandPath)
    }
    catch { Write-Host "未能移除提權小幫手：$($_.Exception.Message)" -ForegroundColor Yellow }
}

# 6. 檔案
if ($Purge) {
    Set-Location -Path $env:TEMP
    Remove-Item -LiteralPath $guardHome -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "已刪除 $guardHome"
}
else {
    Write-Host "保留 $guardHome（設定、紀錄、快照）。要全部刪除請加 -Purge。"
}
Write-Host ''
Write-Host '提醒：' -ForegroundColor Yellow
Write-Host '  - ~/.claude/settings.json 內的 "skipDangerousModePermissionPrompt": true 沒有被移除；不需要免核准模式時請手動刪除。'
Write-Host '  - 雲端同步資料夾中的 ClaudeGuard 子資料夾沒有被移除。'
