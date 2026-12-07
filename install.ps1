#Requires -Version 5.1
<#
.SYNOPSIS
  一鍵安裝 ClaudeGuard（雙擊 Install-ClaudeGuard.cmd 即可；以一般權限執行）。

.DESCRIPTION
  依序：複製檔案 → 編譯 hiddenrun.exe → 寫入 guard.json → Claude Code CLI 與登入（需要時）
  → 免核准設定（你同意時）→ 提權小幫手（有 CoworkVMService 才裝）→ 註冊排程工作
  → 檢查並自動修復（啟動 RC、首次設定、驗證到真的連上）→ 開始功能表捷徑。
  整個過程只會問一個問題（免核准模式，預設「否」）。重複執行是安全的（等同修復／升級）。
  安裝紀錄：%LOCALAPPDATA%\ClaudeGuard\logs\install-時間.txt

.PARAMETER SyncDir
  雲端同步資料夾中給 ClaudeGuard 用的目錄（手機下指令、看狀態）。預設自動找 OneDrive／Dropbox。
.PARAMETER ProjectsRoot
  RC 專案根目錄，預設 %USERPROFILE%\ClaudeProjects（main 伺服器就在這裡）。
.PARAMETER MainDir
  main 伺服器的工作資料夾（不可是使用者主目錄）。
.PARAMETER PermissionMode
  RC 會話的權限模式。沒指定時：沿用 guard.json 的設定，全新安裝則詢問是否免核准。
.PARAMETER AcceptBypass
  免核准模式（bypassPermissions）的同意：不詢問，直接在 ~/.claude/settings.json 加一行
  skipDangerousModePermissionPrompt = true（只動這一行，先備份）。
.PARAMETER DisableSleepOnAC
  插電時不自動睡眠（桌機預設就會處理；筆電要加這個參數才會改）。
.PARAMETER SkipCheck
  不做最後的「檢查並自動修復」，只啟動 RC 伺服器就結束（給自動化腳本用）。
.PARAMETER Yes
  不問任何問題（免核准一律視為「否」，除非同時指定 -AcceptBypass）。
.PARAMETER Auto
  相容舊用法：一鍵安裝本來就是預設行為。

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\install.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\install.ps1 -SyncDir "$env:OneDrive\ClaudeGuard" -AcceptBypass -DisableSleepOnAC
#>
[CmdletBinding()]
param(
    [switch]$Auto,
    [string]$SyncDir = '',
    [string]$ProjectsRoot = '',
    [string]$MainDir = '',
    [ValidateSet('bypassPermissions', 'auto', 'acceptEdits', 'default', 'plan', 'dontAsk')]
    [string]$PermissionMode = '',
    [switch]$AcceptBypass,
    [switch]$NoDesktop,
    [switch]$NoRc,
    [switch]$NoElevated,
    [switch]$SkipCheck,
    [switch]$DisableSleepOnAC,
    [switch]$Yes,
    [switch]$LibOnly,
    [switch]$ElevatedPart
)
$ErrorActionPreference = 'Stop'
$src = $PSScriptRoot
$psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

# 一律用 Windows PowerShell 5.1（排程工作 cmdlet、csc 編譯都以它為準）
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $LibOnly) {
    $relaunch = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    foreach ($k in $PSBoundParameters.Keys) {
        $v = $PSBoundParameters[$k]
        if ($v -is [System.Management.Automation.SwitchParameter]) { if ($v.IsPresent) { $relaunch += "-$k" } }
        else { $relaunch += @("-$k", [string]$v) }
    }
    & $psExe @relaunch
    exit $LASTEXITCODE
}

# 先把自己的參數存起來：下面載入 guard.ps1 時，它同名的 -Yes 參數會蓋掉這個腳本的 $Yes
$Opt = @{
    Yes = $Yes.IsPresent; AcceptBypass = $AcceptBypass.IsPresent; NoDesktop = $NoDesktop.IsPresent; NoRc = $NoRc.IsPresent
    NoElevated = $NoElevated.IsPresent; SkipCheck = $SkipCheck.IsPresent; DisableSleepOnAC = $DisableSleepOnAC.IsPresent
    SyncDir = $SyncDir; ProjectsRoot = $ProjectsRoot; MainDir = $MainDir
    PermissionMode = $PermissionMode; PermissionModeGiven = $PSBoundParameters.ContainsKey('PermissionMode')
}

# 共用工具（ConvertTo-ArgString、Set-ClaudeSettingBool、Build-HiddenRun、Invoke-GuardCheck…）
. (Join-Path $src 'guard.ps1') -Mode Lib

#region ── 工具 ────────────────────────────────────────────────────────────────

$Script:InstallFiles = @(
    'guard.ps1', 'hiddenrun.cs', 'elevated.ps1', 'install.ps1', 'uninstall.ps1',
    'Install-ClaudeGuard.cmd', 'Check-ClaudeGuard.cmd', 'Debug-ClaudeGuard.cmd', 'Uninstall-ClaudeGuard.cmd',
    'README.md', 'guard.example.json')
$Script:InstallRequired = @('guard.ps1', 'hiddenrun.cs', 'install.ps1', 'uninstall.ps1')
$Script:InstallSteps = @('複製檔案', '編譯 hiddenrun.exe', '寫入設定', 'Claude Code CLI 與登入', '免核准設定', '提權小幫手與電源', '註冊排程工作', '檢查並自動修復', '開始功能表捷徑')
$Script:StepNo = 0

function Say {
    param([string]$Msg = '', [string]$Color = 'Gray')
    Write-Host $Msg -ForegroundColor $Color
}

function Write-Step {
    $Script:StepNo++
    $title = $Script:InstallSteps[$Script:StepNo - 1]
    Say ''
    Say ('[{0}/{1}] {2}' -f $Script:StepNo, $Script:InstallSteps.Count, $title) Cyan
}

# 是／否問題。沒有人能回答（-Yes、非互動環境）時回傳預設值
function Read-Answer {
    param([string]$Question, [bool]$Default = $false)
    if ($Opt.Yes -or -not [Environment]::UserInteractive) { return $Default }
    $suffix = '[y/N]'
    if ($Default) { $suffix = '[Y/n]' }
    $ans = ''
    try { $ans = Read-Host "$Question $suffix" } catch { return $Default }
    if (-not $ans) { return $Default }
    return ($ans.Trim() -match '^(y|yes|是|好)$')
}

# 非致命的步驟：失敗只警告並回傳 $null，繼續往下
function Invoke-Soft {
    param([string]$What, [scriptblock]$Do)
    try { return (& $Do) }
    catch {
        Say "  $What 失敗：$($_.Exception.Message)" Yellow
        Write-GuardLog -Level WARN -Msg "安裝：$What 失敗：$($_.Exception.Message)"
        return $null
    }
}

function Test-SamePath {
    param([string]$A, [string]$B)
    if (-not $A -or -not $B) { return $false }
    try { return ([IO.Path]::GetFullPath($A).TrimEnd('\', '/') -ieq [IO.Path]::GetFullPath($B).TrimEnd('\', '/')) }
    catch { return $false }
}

function Get-InstallHome {
    return (Join-Path $env:LOCALAPPDATA 'ClaudeGuard')
}

# 開始功能表的 ClaudeGuard 資料夾（個人的「程式集」；取不到系統路徑時用標準位置）
function Get-StartMenuDir {
    $programs = [Environment]::GetFolderPath('Programs')
    if (-not $programs) { $programs = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs' }
    return (Join-Path $programs 'ClaudeGuard')
}

# 雲端同步資料夾的預設位置：找得到 OneDrive／Dropbox 才用，否則不啟用遠端指令
function Get-SyncDirGuess {
    foreach ($v in @($env:OneDrive, $env:OneDriveConsumer, $env:OneDriveCommercial, (Join-Path $env:USERPROFILE 'Dropbox'))) {
        if ($v -and (Test-Path -LiteralPath $v)) { return (Join-Path $v 'ClaudeGuard') }
    }
    return ''
}

#endregion

#region ── 決策（純函式，有測試）────────────────────────────────────────────────

# 權限模式與免核准同意。回傳 @{ Mode; Ask; Consent }
#   Ask：需要問使用者「要不要免核准」（答「是」→ Mode=bypassPermissions、Consent；答「否」→ Mode 不是 bypass）
#   Consent：已有同意（-AcceptBypass、guard.json 記錄過、或 settings.json 本來就是 true）
function Get-PermissionPlan {
    param([hashtable]$Existing, [hashtable]$O, [string]$SettingState)
    $plan = @{ Mode = 'default'; Ask = $false; Consent = $false }
    $rc = $null
    if ($Existing -and $Existing.Rc -is [hashtable]) { $rc = $Existing.Rc }
    $existingMode = ''
    if ($rc -and $rc.DefaultPermissionMode) { $existingMode = [string]$rc.DefaultPermissionMode }
    $evidence = ($SettingState -eq 'true') -or ($rc -and $rc.BypassAccepted -eq $true)
    $explicit = $O.PermissionModeGiven -or $O.AcceptBypass
    if ($O.PermissionModeGiven) { $plan.Mode = [string]$O.PermissionMode }
    elseif ($O.AcceptBypass) { $plan.Mode = 'bypassPermissions' }
    elseif ($existingMode) { $plan.Mode = $existingMode }
    if ($plan.Mode -eq 'bypassPermissions') {
        if ($O.AcceptBypass -or $evidence) { $plan.Consent = $true }
        else { $plan.Ask = $true }
    }
    elseif ($plan.Mode -eq 'default' -and -not $explicit) { $plan.Ask = $true }   # 提供升級成免核准的機會
    return $plan
}

# 由既有的 guard.json 內容與參數組出新的設定（不寫檔）。回傳 @{ Config; Notes }
function New-InstallConfig {
    param([hashtable]$Existing, [hashtable]$O, [hashtable]$Perm)
    $cfg = $Existing
    if (-not ($cfg -is [hashtable])) { $cfg = @{} }
    $notes = New-Object System.Collections.Generic.List[string]
    foreach ($k in @('Desktop', 'Rc', 'Install')) { if (-not ($cfg[$k] -is [hashtable])) { $cfg[$k] = @{} } }
    $userHome = [string]$env:USERPROFILE

    $syncSource = 'existing'
    if ($O.SyncDir) { $cfg.SyncDir = $O.SyncDir; $syncSource = 'option' }
    elseif (-not $cfg.Contains('SyncDir')) {
        $cfg.SyncDir = (Get-SyncDirGuess)
        $syncSource = 'none'
        if ($cfg.SyncDir) { $syncSource = 'guess' }
    }

    if ($O.ProjectsRoot) { $cfg.Rc.ProjectsRoot = $O.ProjectsRoot }
    $root = [string]$cfg.Rc.ProjectsRoot
    if (-not $root -or (Test-SamePath $root $userHome)) {
        if ($root) { [void]$notes.Add('RC 專案根目錄不能是使用者主目錄（Claude 不會把主目錄存成「已信任」），改用 ClaudeProjects 子資料夾') }
        $cfg.Rc.ProjectsRoot = Join-Path $userHome 'ClaudeProjects'
    }

    $servers = @($cfg.Rc.Servers | Where-Object { $_ -is [hashtable] })
    if ($servers.Count -eq 0) { $servers = @(@{ Name = 'main'; Dir = '' }) }
    foreach ($s in $servers) {
        if ([string]$s.Name -eq 'main' -and $O.MainDir) { $s.Dir = $O.MainDir }
        if ($s.Dir -and (Test-SamePath ([string]$s.Dir) $userHome)) {
            if ([string]$s.Name -eq 'main') { $s.Dir = [string]$cfg.Rc.ProjectsRoot }
            else { $s.Dir = Join-Path ([string]$cfg.Rc.ProjectsRoot) ([string]$s.Name) }
            [void]$notes.Add("RC 伺服器 $($s.Name) 不能放在使用者主目錄，改用 $($s.Dir)")
        }
    }
    $cfg.Rc.Servers = $servers

    $cfg.Rc.DefaultPermissionMode = [string]$Perm.Mode
    if ($Perm.Mode -eq 'bypassPermissions' -and $Perm.Consent) { $cfg.Rc.BypassAccepted = $true }
    if ($O.NoDesktop) { $cfg.Desktop.Enabled = $false }
    if ($O.NoRc) { $cfg.Rc.Enabled = $false }
    return @{ Config = $cfg; Notes = $notes.ToArray(); SyncSource = $syncSource }
}

# 開始功能表捷徑的內容（純資料；建立捷徑的動作在 New-InstallShortcuts）
function Get-ShortcutSpecs {
    param([string]$GuardHome, [string]$PsExe)
    $guard = Join-Path $GuardHome 'guard.ps1'
    $exe = Join-Path $GuardHome 'hiddenrun.exe'
    $hiddenArgs = {
        param([string[]]$GuardArgs)
        ConvertTo-ArgString (@('run', '--', $PsExe, '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $guard) + $GuardArgs)
    }
    $window = { param([string[]]$GuardArgs) ConvertTo-ArgString (@('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', $guard) + $GuardArgs) }
    return @(
        @{ Name = 'ClaudeGuard 檢查並修復'; Target = (Join-Path $GuardHome 'Check-ClaudeGuard.cmd'); Args = ''; Icon = 'shell32.dll,238' }
        @{ Name = 'ClaudeGuard 除錯包'; Target = (Join-Path $GuardHome 'Debug-ClaudeGuard.cmd'); Args = ''; Icon = 'shell32.dll,22' }
        @{ Name = 'ClaudeGuard 狀態'; Target = (Join-Path $env:WINDIR 'notepad.exe'); Args = ('"{0}"' -f (Join-Path $GuardHome 'logs\status.txt')); Icon = 'shell32.dll,23' }
        @{ Name = 'ClaudeGuard 立即完整檢查'; Target = $exe; Args = (& $hiddenArgs @('-Mode', 'Probe')); Icon = 'shell32.dll,238' }
        @{ Name = 'ClaudeGuard 暫停守護'; Target = $exe; Args = (& $hiddenArgs @('-Mode', 'Cmd', '-Command', 'pause')); Icon = 'shell32.dll,131' }
        @{ Name = 'ClaudeGuard 恢復守護'; Target = $exe; Args = (& $hiddenArgs @('-Mode', 'Cmd', '-Command', 'resume')); Icon = 'shell32.dll,137' }
        @{ Name = '關閉 Claude 並保持關閉'; Target = $exe; Args = (& $hiddenArgs @('-Mode', 'Cmd', '-Command', 'desktop-off')); Icon = 'shell32.dll,27' }
        @{ Name = '開啟 Claude（恢復守護）'; Target = $exe; Args = (& $hiddenArgs @('-Mode', 'Cmd', '-Command', 'desktop-on')); Icon = 'shell32.dll,137' }
        @{ Name = 'ClaudeGuard RC 首次設定'; Target = $PsExe; Args = (ConvertTo-ArgString @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guard, '-Mode', 'Setup', '-Command', 'firstrun')); Icon = 'shell32.dll,238' }
        @{ Name = 'ClaudeGuard 診斷報告'; Target = $PsExe; Args = (& $window @('-Mode', 'Diag')); Icon = 'shell32.dll,238' }
        @{ Name = '移除 ClaudeGuard'; Target = (Join-Path $GuardHome 'Uninstall-ClaudeGuard.cmd'); Args = ''; Icon = 'shell32.dll,31' }
    )
}

#endregion

#region ── 動作 ────────────────────────────────────────────────────────────────

# 複製安裝檔（先寫暫存檔再改名，執行中的排程不會讀到寫一半的 guard.ps1）；順便移除下載檔案的「網路來源」標記。
# 回傳 @{ copied; skipped; missing; same }
function Copy-InstallFiles {
    param([string]$From, [string]$To)
    $r = @{ copied = @(); skipped = @(); missing = @(); same = $false }
    foreach ($f in $Script:InstallRequired) {
        if (-not (Test-Path -LiteralPath (Join-Path $From $f))) { $r.missing += $f }
    }
    if ($r.missing.Count -gt 0) { return $r }
    if (-not (Test-Path -LiteralPath $To)) { New-Item -ItemType Directory -Path $To -Force | Out-Null }
    $r.same = (Test-SamePath $From $To)
    foreach ($f in $Script:InstallFiles) {
        $a = Join-Path $From $f
        if (-not (Test-Path -LiteralPath $a)) { $r.skipped += $f; continue }
        if ($r.same) { continue }
        $b = Join-Path $To $f
        $tmp = $b + '.new'
        Copy-Item -LiteralPath $a -Destination $tmp -Force
        Move-Item -LiteralPath $tmp -Destination $b -Force
        $r.copied += $f
    }
    # 只處理我們自己的檔案（來源資料夾可能是「下載」，不能動別人的檔案）
    if (Get-Command Unblock-File -ErrorAction SilentlyContinue) {
        foreach ($f in $Script:InstallFiles) {
            foreach ($d in @($To, $From)) {
                $p = Join-Path $d $f
                if (Test-Path -LiteralPath $p) {
                    try { Unblock-File -LiteralPath $p -ErrorAction SilentlyContinue } catch { }     # 解除封鎖失敗不影響安裝
                }
            }
        }
    }
    return $r
}

function New-InstallShortcuts {
    param([object[]]$Specs, [string]$Dir, [string]$WorkDir)
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    $ws = New-Object -ComObject WScript.Shell
    foreach ($sp in $Specs) {
        $lnk = $ws.CreateShortcut((Join-Path $Dir ($sp.Name + '.lnk')))
        $lnk.TargetPath = [string]$sp.Target
        $lnk.Arguments = [string]$sp.Args
        $lnk.WorkingDirectory = $WorkDir
        $lnk.IconLocation = [string]$sp.Icon
        $lnk.Save()
    }
}

# 以 claude.ai 帳號登入（開瀏覽器）。最多等 10 分鐘；回傳是否已登入（判斷不了回傳 $null）
function Invoke-CliLogin {
    param([string]$Cli)
    $p = Start-Process -FilePath $Cli -ArgumentList @('auth', 'login') -NoNewWindow -PassThru
    if (-not $p.WaitForExit(600000)) {
        try { Stop-PidTree -ProcId $p.Id -Force } catch { }
        Say '  等了 10 分鐘還沒完成登入，先略過（稍後可執行「ClaudeGuard 檢查並修復」繼續）' Yellow
    }
    return (Get-AuthStatus $Cli).ok
}

# Invoke-GuardCheck 的回傳值裡挑出結果物件（防止途中有多餘輸出混進來）
function Select-CheckResult {
    param($Raw)
    $hits = @(@($Raw) | Where-Object { $_ -is [hashtable] -and $_.ContainsKey('Counts') })
    if ($hits.Count -eq 0) { return $null }
    return $hits[$hits.Count - 1]
}

#endregion

#region ── 主流程 ──────────────────────────────────────────────────────────────

# 回傳結束碼：0 = 安裝完成且檢查沒有失敗項；1 = 中斷，或檢查還有失敗項
function Invoke-Install {
    $Script:StepNo = 0
    $guardHome = Get-InstallHome
    $exitCode = 0
    $transcript = ''
    $savedMode = $Script:Mode
    $savedConsole = $Script:Console
    try {
        $logDir = Join-Path $guardHome 'logs'
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        $transcript = Join-Path $logDir ('install-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
        Start-Transcript -Path $transcript -Force | Out-Null
        Get-ChildItem -LiteralPath $logDir -Filter 'install-*.txt' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -Skip 5 | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    catch { $transcript = '' }

    try {
        $Script:Mode = 'Setup'
        Say ''
        Say "══ ClaudeGuard v$Script:GuardVersion 一鍵安裝 ══" Cyan
        if ([Environment]::OSVersion.Platform -eq 'Win32NT') {
            $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            if ($isAdmin) { Say '注意：目前是以系統管理員身分執行。建議關閉後用「一般方式」雙擊 Install-ClaudeGuard.cmd（排程工作要登記在你平常使用的帳號下）。' Yellow }
        }
        Say "安裝位置：$guardHome"
        Say '接下來會自動完成（約 3～10 分鐘）：'
        Say '  1. 複製檔案、用 Windows 內建的 csc 編譯小幫手 hiddenrun.exe'
        Say '  2. 沒有 Claude Code CLI 就安裝官方版；還沒登入就開瀏覽器請你登入 claude.ai'
        Say '  3. 註冊排程工作 → 啟動 Remote Control → 逐項檢查並自動修復，直到 RC 真的連上'
        Say '  4. 桌機會順便把「插電時自動睡眠」關掉（睡著時 RC 會離線；移除時會還原）'
        Say '需要你動手的只有：瀏覽器登入、以及新視窗回答 y（只有第一次）。'
        Say '安裝過程不會改動 Claude 的任何檔案；唯一例外是（你同意時）在 ~/.claude/settings.json 加一行免核准設定，並先備份。'

        # ── 讀既有設定、決定權限模式（唯一的問題）──────────────────────────────
        $cfgPath = Join-Path $guardHome 'guard.json'
        $existing = $null
        if (Test-Path -LiteralPath $cfgPath) {
            try { $existing = Read-JsonFile $cfgPath }
            catch {
                $bad = $cfgPath + '.bad-' + (Get-Date -Format 'yyyyMMddHHmmss')
                Say "guard.json 無法解析（$($_.Exception.Message)），已改名為 $(Split-Path -Leaf $bad)，重新建立" Yellow
                Copy-Item -LiteralPath $cfgPath -Destination $bad -Force
            }
        }
        if (-not ($existing -is [hashtable])) { $existing = @{} }
        $rcEnabled = -not $Opt.NoRc
        if ($existing.Rc -is [hashtable] -and $existing.Rc.Contains('Enabled') -and $existing.Rc.Enabled -eq $false) { $rcEnabled = $false }
        $perm = Get-PermissionPlan -Existing $existing -O $Opt -SettingState (Get-ClaudeSettingBool $Script:ClaudeBypassKey)
        if ($perm.Ask -and $rcEnabled) {
            Say ''
            Say '唯一需要你決定的事：RC 會話要不要用「免核准」模式？' White
            Say '  是：手機傳來的指示可直接在這台電腦執行指令、修改檔案，不再逐項詢問（適合無人值守；風險較高）。'
            Say '      會在 ~/.claude/settings.json 加一行 "skipDangerousModePermissionPrompt": true（只動這一行，先備份）。'
            Say '  否：每個動作都要在手機上按核准（較安全）。之後想改，重新執行安裝並回答 y 即可。'
            if (Read-Answer '要使用免核准模式嗎？' $false) { $perm.Mode = 'bypassPermissions'; $perm.Consent = $true }
            elseif ($perm.Mode -eq 'bypassPermissions') { $perm.Mode = 'default' }
        }
        elseif ($perm.Ask -and $perm.Mode -eq 'bypassPermissions') { $perm.Mode = 'default' }
        $perm.Ask = $false
        if ($perm.Mode -eq 'bypassPermissions' -and -not $perm.Consent) { $perm.Mode = 'default' }

        # ── 1. 複製檔案 ──────────────────────────────────────────────────────────
        Write-Step
        $cp = Copy-InstallFiles -From $src -To $guardHome
        if ($cp.missing.Count -gt 0) {
            throw "安裝檔不完整，缺少：$($cp.missing -join '、')。請把 zip 的內容全部解壓縮到同一個資料夾後再執行（不要直接在 zip 裡雙擊）"
        }
        if ($cp.same) { Say '  已在安裝位置執行，略過複製' }
        else { Say "  已複製 $($cp.copied.Count) 個檔案" Green }
        Initialize-Guard
        Import-State
        Write-GuardLog -Level ACT -Msg "安裝開始（v$Script:GuardVersion，來源 $src）"

        # ── 2. 編譯 hiddenrun.exe ────────────────────────────────────────────────
        Write-Step
        Say '  編譯中（約 10 秒）…'
        $b = Build-HiddenRun -HomeDir $guardHome
        if (-not $b.ok) { throw $b.msg }
        Say "  OK：$($b.msg)" Green

        # ── 3. 寫入設定 ──────────────────────────────────────────────────────────
        Write-Step
        $built = New-InstallConfig -Existing $existing -O $Opt -Perm $perm
        $newCfg = $built.Config
        foreach ($n in $built.Notes) { Say "  $n" Yellow }
        New-Item -ItemType Directory -Path ([string]$newCfg.Rc.ProjectsRoot) -Force | Out-Null
        Write-JsonFile -Path $cfgPath -Obj $newCfg
        Initialize-Guard     # 重新載入設定（含雲端同步資料夾的路徑）
        Import-State
        Say "  設定檔：$cfgPath" Green
        if ($perm.Mode -eq 'bypassPermissions') { Say '  RC 權限模式：免核准' } else { Say "  RC 權限模式：$($perm.Mode)（每個動作在手機核准）" }
        if ($Script:P.SyncHost) {
            Say "  手機遠端指令與狀態檔：$($Script:P.SyncHost)"
            if ($built.SyncSource -eq 'guess') { Say '  （自動找到的雲端資料夾；不想用就把 guard.json 的 SyncDir 清空。RC 本身不受影響）' }
        }
        else { Say '  沒有找到 OneDrive／Dropbox：不啟用手機遠端指令（RC 本身不受影響；要用時在 guard.json 設定 SyncDir）' }

        # ── 4. Claude Code CLI 與登入 ────────────────────────────────────────────
        Write-Step
        $cli = ''
        if (-not $Script:Cfg.Rc.Enabled) { Say '  Remote Control 已停用，略過' }
        else {
            $cli = Find-ClaudeCli
            if (-not $cli) {
                Say '  找不到 Claude Code CLI，安裝官方版（約 1～2 分鐘）…'
                $cli = [string](@(Invoke-Soft 'CLI 安裝' { Install-ClaudeCli }) | Select-Object -Last 1)
                if (-not $cli) { Say '  CLI 安裝沒有成功；稍後「檢查並自動修復」會再試一次' Yellow }
            }
            if ($cli) {
                Say "  CLI：$cli" Green
                $auth = Get-AuthStatus $cli
                $loggedIn = $auth.ok
                if ($loggedIn -eq $false) {
                    Say "  還沒用 claude.ai 帳號登入（目前：$(Format-Val $auth.method)）。RC 只接受 claude.ai 訂閱登入。" Yellow
                    Say '  即將開啟瀏覽器：請選 claude.ai 帳號並完成授權，完成後會自動繼續。' White
                    $loggedIn = @(Invoke-Soft '登入' { Invoke-CliLogin -Cli $cli }) | Select-Object -Last 1
                }
                if ($loggedIn -eq $true) { Say '  已登入 claude.ai' Green }
                elseif ($loggedIn -eq $false) { Say '  尚未登入；稍後「檢查並自動修復」會再引導一次' Yellow }
            }
        }

        # ── 5. 免核准設定 ────────────────────────────────────────────────────────
        Write-Step
        if ($Script:Cfg.Rc.Enabled -and $perm.Mode -eq 'bypassPermissions') {
            if ((Get-ClaudeSettingBool $Script:ClaudeBypassKey) -eq 'true') {
                Say '  ~/.claude/settings.json 本來就有免核准設定，不需修改' Green
            }
            else {
                $sb = Set-ClaudeSettingBool -Key $Script:ClaudeBypassKey -Value $true
                if ($sb.ok -and $sb.changed) {
                    Say '  已在 ~/.claude/settings.json 加入 skipDangerousModePermissionPrompt（只動這一行）' Green
                    Say "  備份：$($sb.backup)"
                    [void](Set-GuardConfigValue -KeyPath @('Install', 'BypassAddedByGuard') -Value $true)
                }
                elseif (-not $sb.ok) {
                    Say "  沒有修改 settings.json：$($sb.reason)" Yellow
                    Say '  RC 會暫時改成每個動作都要核准；修好檔案後執行「ClaudeGuard 檢查並修復」即可補上。' Yellow
                }
            }
        }
        else { Say '  不需要（RC 權限模式不是免核准）' }

        # ── 6. 提權小幫手與電源 ──────────────────────────────────────────────────
        Write-Step
        if ($Opt.NoElevated) { Say '  已指定略過提權小幫手' }
        elseif (Get-Service -Name 'CoworkVMService' -ErrorAction SilentlyContinue) {
            Say '  這台電腦有 CoworkVMService（Claude Desktop 更新時可能卡住它）。接下來會跳出系統管理員確認，'
            Say '  用來安裝只能停止／啟動白名單服務的小幫手；按「否」也能繼續，只是少這項功能。' White
            [void](Invoke-Soft '提權小幫手' {
                    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -ElevatedPart' -f (Join-Path $guardHome 'install.ps1')
                    $ep = Start-Process -FilePath $psExe -Verb RunAs -Wait -PassThru -ArgumentList $argLine
                    if ($ep.ExitCode -eq 0) { Say '  提權小幫手已安裝' Green } else { Say "  提權小幫手安裝失敗（結束碼 $($ep.ExitCode)）" Yellow }
                })
        }
        else { Say '  不需要（沒有 CoworkVMService）' }
        if ($Opt.DisableSleepOnAC) {
            [void](Invoke-Soft '電源設定' {
                    $sl = Set-AcSleepNever
                    if ($sl.ok) {
                        Say "  $($sl.msg)" Green
                        if ($sl.prevSec -ge 0) { [void](Set-GuardConfigValue -KeyPath @('Install', 'PrevAcSleepSec') -Value $sl.prevSec) }
                    }
                    else { Say "  無法設定插電睡眠：$($sl.msg)" Yellow }
                })
        }

        # ── 7. 註冊排程工作 ──────────────────────────────────────────────────────
        Write-Step
        $failed = 1
        $reg = Invoke-Soft '註冊排程工作' { Register-GuardTasks }
        if ($null -ne $reg) { $failed = [int](@($reg)[-1]) }
        if ($failed -gt 0) { Say "  有 $failed 項沒註冊成功（見上方訊息）；下一步會再試。常見原因：群組原則限制" Yellow }

        # ── 8. 檢查並自動修復 ────────────────────────────────────────────────────
        Write-Step
        $cr = $null
        if ($Opt.SkipCheck) {
            Say '  已指定略過；只啟動 RC 伺服器'
            [void](Invoke-Soft '啟動' { Start-GuardNow })
        }
        else {
            Say '  啟動 Remote Control、逐項檢查，遇到問題自動修復並再檢查（最多等 12 分鐘）。'
            Say '  可能會有：瀏覽器登入、新視窗回答 y（Enable Remote Control? / Trust …?）。' White
            $Script:Mode = 'Check'
            $Script:Console = $true
            # 檢查流程（Read-YesNo）裡的一般提問一律當「是」；免核准這類安全相關的同意仍須本人，上面早已問過
            Set-Variable -Name Yes -Value ([switch]$true)
            $cr = Select-CheckResult (Invoke-Soft '檢查並修復' { Invoke-GuardCheck -Fix -WaitMin 12 })
            $Script:Mode = 'Setup'
        }

        # ── 9. 開始功能表捷徑 ────────────────────────────────────────────────────
        Write-Step
        [void](Invoke-Soft '建立捷徑' {
                New-InstallShortcuts -Specs (Get-ShortcutSpecs -GuardHome $guardHome -PsExe $psExe) -Dir (Get-StartMenuDir) -WorkDir $guardHome
                Say '  已建立開始功能表資料夾「ClaudeGuard」' Green
            })

        # ── 完成 ────────────────────────────────────────────────────────────────
        Say ''
        $fails = 0
        $warns = 0
        if ($cr) { $fails = [int]$cr.Counts.FAIL; $warns = [int]$cr.Counts.WARN }
        if ($cr -and $fails -eq 0) { Say '══ 安裝完成 ══' Green }
        elseif ($cr) { Say "══ 安裝完成，但還有 $fails 項沒通過（見上方檢查結果）══" Yellow; $exitCode = 1 }
        elseif ($Opt.SkipCheck) { Say '══ 安裝完成（已略過最後檢查）══' Green }
        else { Say '══ 安裝完成，但最後的檢查沒有跑完（見上方訊息）══' Yellow; $exitCode = 1 }
        Say "狀態檔（本機）：$(Join-Path $guardHome 'logs\status.txt')"
        if ($Script:P.SyncHost) {
            Say "手機看狀態：$(Join-Path $Script:P.SyncHost 'status.txt')"
            Say "手機下指令：在 $(Join-Path $Script:P.SyncHost 'inbox') 建立名為 restart、probe、check、pause… 的檔案或資料夾"
        }
        if ($Script:Cfg.Rc.Enabled) {
            foreach ($srv in @(Get-RcServers | Where-Object { $_.Enabled })) { Say "手機／網頁：在 claude.ai/code 的會話清單找「$($srv.Title)」" }
        }
        Say '之後有任何狀況：開始功能表 →「ClaudeGuard 檢查並修復」；仍不行就用「ClaudeGuard 除錯包」。'
        if ($warns -gt 0) { Say "（另有 $warns 項「注意」，不影響運作；詳見上方或 logs\check.txt）" }
        if ($transcript) { Say "安裝紀錄：$transcript" }
    }
    catch {
        $exitCode = 1
        Say ''
        Say "安裝中斷：$($_.Exception.Message)" Red
        try { Write-GuardLog -Level ERROR -Msg "安裝中斷：$($_.Exception.Message)`n$($_.ScriptStackTrace)" } catch { }
        if ($transcript) { Say "安裝紀錄：$transcript（請把這個檔案，或這個視窗的內容傳給我）" Yellow }
        else { Say '請把這個視窗的內容傳給我。' Yellow }
    }
    finally {
        $Script:Mode = $savedMode
        $Script:Console = $savedConsole
        if ($transcript) { try { Stop-Transcript | Out-Null } catch { } }
    }
    return [int]$exitCode
}

#endregion

if ($LibOnly) { return }

#region ── 提權部分（由下方以 RunAs 呼叫）─────────────────────────────────────

if ($ElevatedPart) {
    $guardHome = Get-InstallHome
    $pf = Join-Path $env:ProgramFiles 'ClaudeGuard'
    New-Item -ItemType Directory -Path $pf -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $guardHome 'hiddenrun.exe') -Destination (Join-Path $pf 'hiddenrun.exe') -Force
    Copy-Item -LiteralPath (Join-Path $src 'elevated.ps1') -Destination (Join-Path $pf 'elevated.ps1') -Force
    Get-ChildItem -LiteralPath $pf -File | Unblock-File -ErrorAction SilentlyContinue
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $argStr = ConvertTo-ArgString @('run', '--wait', '--timeout', '120', '--', $psExe, '-NoProfile', '-NonInteractive',
        '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $pf 'elevated.ps1'))
    $action = New-ScheduledTaskAction -Execute (Join-Path $pf 'hiddenrun.exe') -Argument $argStr -WorkingDirectory $pf
    $prin = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
    Register-ScheduledTask -TaskName 'ClaudeGuard-Elevated' -TaskPath '\' -Action $action -Principal $prin -Settings $set `
        -Description 'ClaudeGuard：停止/啟動白名單服務（僅按需執行）' -Force | Out-Null
    exit 0
}

#endregion

$installResult = @(Invoke-Install)
exit [int]$installResult[$installResult.Count - 1]
