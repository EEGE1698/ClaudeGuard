#Requires -Version 5.1
<#
.SYNOPSIS
  移除 ClaudeGuard（雙擊 Uninstall-ClaudeGuard.cmd 即可）。

.DESCRIPTION
  先優雅停止 RC 伺服器，再移除所有 ClaudeGuard-* 排程工作、開始功能表捷徑與提權小幫手；
  還原安裝時改過的插電睡眠設定；安裝時若替你在 ~/.claude/settings.json 加過免核准設定，會詢問是否還原
  （只改那一個值，並先備份）。預設保留 %LOCALAPPDATA%\ClaudeGuard（設定、紀錄、快照）；加 -Purge 一併刪除。

.PARAMETER Purge
  連同 %LOCALAPPDATA%\ClaudeGuard（設定、紀錄、備份）一併刪除。
.PARAMETER RevertBypass
  不詢問，直接還原安裝時加的免核准設定（只在該設定是 ClaudeGuard 加的時候才處理）。
.PARAMETER KeepBypass
  不詢問，保留免核准設定。
.PARAMETER Yes
  不問任何問題（免核准設定依預設還原；其餘依指定的參數）。

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
  powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -Purge -Yes
#>
[CmdletBinding()]
param(
    [switch]$Purge,
    [switch]$RevertBypass,
    [switch]$KeepBypass,
    [switch]$Yes,
    [switch]$ElevatedPart,
    [Parameter(DontShow)][switch]$NoRelaunch    # 測試用：不要改用 Windows PowerShell 5.1 重新執行
)
$ErrorActionPreference = 'Stop'
# 注意：PowerShell 變數名稱不分大小寫，而且下面載入 guard.ps1 是 dot-source（在同一個範圍執行）。
# 所以這個檔案的變數不能和 guard.ps1 的參數（GuardHome、Mode、Command、Yes、Fix…）或 $Script: 變數（Cfg、P、State…）同名，
# 否則會被蓋掉（曾經因為叫 $guardHome 而在載入後變成空字串）。
$installHome = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
$pf = Join-Path $env:ProgramFiles 'ClaudeGuard'

if ($ElevatedPart) {
    Unregister-ScheduledTask -TaskName 'ClaudeGuard-Elevated' -Confirm:$false -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $pf) { Remove-Item -LiteralPath $pf -Recurse -Force -ErrorAction SilentlyContinue }
    exit 0
}

if ($PSVersionTable.PSEdition -eq 'Core' -and -not $NoRelaunch) {
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $relaunch = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    foreach ($k in $PSBoundParameters.Keys) {
        $v = $PSBoundParameters[$k]
        if ($v -is [System.Management.Automation.SwitchParameter]) { if ($v.IsPresent) { $relaunch += "-$k" } }
        else { $relaunch += @("-$k", [string]$v) }
    }
    & $ps @relaunch
    exit $LASTEXITCODE
}

# 先把自己的參數存起來（載入 guard.ps1 時它同名的參數會蓋掉）
$optYes = $Yes.IsPresent
$optPurge = $Purge.IsPresent

function Read-Answer {
    param([string]$Question, [bool]$Default = $false)
    if ($optYes -or -not [Environment]::UserInteractive) { return $Default }
    $suffix = '[y/N]'
    if ($Default) { $suffix = '[Y/n]' }
    $ans = ''
    try { $ans = Read-Host "$Question $suffix" } catch { return $Default }
    if (-not $ans) { return $Default }
    return ($ans.Trim() -match '^(y|yes|是|好)$')
}

Write-Host '══ 移除 ClaudeGuard ══' -ForegroundColor Cyan

if (-not $optYes) {
    if (-not [Environment]::UserInteractive) {
        Write-Host '無法詢問確認（非互動環境）。要直接移除請加 -Yes。' -ForegroundColor Yellow
        exit 1
    }
    if (-not (Read-Answer '確定要移除 ClaudeGuard 嗎？（Claude 本身不受影響）' $false)) { Write-Host '已取消。'; exit 0 }
    if (-not $optPurge) {
        if (Read-Answer '要連同設定、紀錄與備份（%LOCALAPPDATA%\ClaudeGuard）一起刪除嗎？' $false) { $optPurge = $true }
    }
}

# 讀安裝時留下的記錄（用共用工具；找不到就略過還原動作）
$libOk = $false
$savedCfg = $null
$guardPs1 = Join-Path $PSScriptRoot 'guard.ps1'
if (-not (Test-Path -LiteralPath $guardPs1)) { $guardPs1 = Join-Path $installHome 'guard.ps1' }
if (Test-Path -LiteralPath $guardPs1) {
    try {
        . $guardPs1 -Mode Lib
        $libOk = $true
        $savedCfg = Read-JsonFile (Join-Path $installHome 'guard.json')
    }
    catch { Write-Host "  無法載入共用工具，略過設定還原：$($_.Exception.Message)" -ForegroundColor Yellow }
}
$inst = @{}
if ($savedCfg -is [hashtable] -and $savedCfg.Install -is [hashtable]) { $inst = $savedCfg.Install }
$bypassPending = $false      # ClaudeGuard 加的免核准那一行，現在是否還在

# 1. 先停排程，避免移除途中又被拉起
foreach ($t in @(Get-ScheduledTask -TaskName 'ClaudeGuard-*' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -notlike 'ClaudeGuard-RC-*' -and $_.TaskName -ne 'ClaudeGuard-Elevated' })) {
    Disable-ScheduledTask -TaskName $t.TaskName -ErrorAction SilentlyContinue | Out-Null
}

# 2. 優雅停止 RC 伺服器（監督程式看到 .stop 會送 Ctrl+C，會話不封存）
$rcDir = Join-Path $installHome 'rc'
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
$programs = [Environment]::GetFolderPath('Programs')
if (-not $programs) { $programs = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs' }
$menu = Join-Path $programs 'ClaudeGuard'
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

# 6. 還原安裝時改過的系統設定
if ($libOk) {
    # 插電睡眠：只在目前仍是「從不」時才還原（使用者後來自己改過就不動）
    $prev = -1
    try { $prev = [int]$inst.PrevAcSleepSec } catch { $prev = -1 }
    if ($prev -gt 0) {
        try {
            $now = Get-SleepTimeouts
            if ($now -and $now.AcSec -eq 0) {
                $mins = [int][Math]::Ceiling($prev / 60)
                $r = Invoke-Exe -File (Join-Path $env:WINDIR 'System32\powercfg.exe') -Arguments @('/change', 'standby-timeout-ac', [string]$mins) -TimeoutSec 20
                if ($r.Code -eq 0) { Write-Host "已還原插電睡眠：$mins 分鐘" } else { Write-Host '還原插電睡眠失敗；請到「電源與睡眠」自行調整' -ForegroundColor Yellow }
            }
        }
        catch { Write-Host "還原插電睡眠失敗：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
    # 免核准設定：只處理 ClaudeGuard 自己加的、而且現在還是 true 的；改成 false（等於沒設定），其餘內容逐字不變
    # （使用者後來自己拿掉或改過就不動，也不新增任何內容）
    if ($inst.BypassAddedByGuard -eq $true -and (Get-ClaudeSettingBool $Script:ClaudeBypassKey) -eq 'true') { $bypassPending = $true }
    if ($bypassPending -and -not $KeepBypass) {
        $doRevert = $RevertBypass.IsPresent
        if (-not $doRevert) {
            Write-Host '安裝時，ClaudeGuard 替你在 ~/.claude/settings.json 加了 "skipDangerousModePermissionPrompt": true（免核准模式）。'
            $doRevert = Read-Answer '要一併還原嗎？（只改這一個值，並先備份；之後再用 Claude 的免核准模式時會重新詢問一次）' $true
        }
        if ($doRevert) {
            $rb = Set-ClaudeSettingBool -Key $Script:ClaudeBypassKey -Value $false
            if ($rb.ok) {
                $msg = '已還原免核准設定（設為 false）'
                if ($rb.backup) { $msg += "，備份：$($rb.backup)" }
                Write-Host $msg
            }
            else { Write-Host "沒有修改 settings.json：$($rb.reason)" -ForegroundColor Yellow }
        }
    }
}

# 7. 檔案
if ($optPurge) {
    Set-Location -Path $env:TEMP
    for ($i = 0; $i -lt 3; $i++) {
        Remove-Item -LiteralPath $installHome -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $installHome)) { break }
        Start-Sleep -Seconds 2      # 剛結束的程序可能還握著檔案
    }
    if (Test-Path -LiteralPath $installHome) { Write-Host "有檔案刪不掉（可能還在使用中）：$installHome。重新開機後可手動刪除。" -ForegroundColor Yellow }
    else { Write-Host "已刪除 $installHome" }
}
else {
    Write-Host "保留 $installHome（設定、紀錄、快照）。要全部刪除請加 -Purge。"
}
Write-Host ''
Write-Host '提醒：' -ForegroundColor Yellow
if ($bypassPending -and $KeepBypass) {
    Write-Host '  - ~/.claude/settings.json 內的 "skipDangerousModePermissionPrompt": true 依你的選擇保留；不需要免核准模式時請手動改掉。'
}
Write-Host '  - 雲端同步資料夾中的 ClaudeGuard 子資料夾沒有被移除，可自行刪除。'
Write-Host '  - Claude Code CLI、Claude Desktop 與 Claude 的設定、登入、對話紀錄都沒有動過。'
