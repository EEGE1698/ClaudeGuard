#Requires -Version 5.1
<#
.SYNOPSIS
  安裝 ClaudeGuard（以一般權限執行；只有提權小幫手那一步會跳出系統管理員確認）。

.DESCRIPTION
  1. 複製檔案到 %LOCALAPPDATA%\ClaudeGuard，並用 Windows 內建 csc.exe 編譯 hiddenrun.exe
  2. 建立 / 更新 guard.json
  3. 檢查 Claude Code CLI 與登入；需要時代設免核准模式（skipDangerousModePermissionPrompt）
  4. 安裝提權小幫手（Program Files + 最高權限排程工作，只能停/啟白名單服務）
  5. 註冊排程工作、RC 首次設定（開新視窗回答 y）、啟動
  6. 建立開始功能表捷徑

.PARAMETER SyncDir
  雲端同步資料夾中給 ClaudeGuard 用的目錄（手機下指令、看狀態）。例：$env:OneDrive\ClaudeGuard
.PARAMETER ProjectsRoot
  RC 專案根目錄，預設 %USERPROFILE%\ClaudeProjects。main 伺服器預設就在這裡。
.PARAMETER MainDir
  main 伺服器的工作資料夾（不可是使用者主目錄）。
.PARAMETER PermissionMode
  RC 會話的權限模式，預設 bypassPermissions（不需要手機核准）。
.PARAMETER AcceptBypass
  不詢問，直接在 ~/.claude/settings.json 設定 skipDangerousModePermissionPrompt=true。
.PARAMETER DisableSleepOnAC
  插電時不自動睡眠（電腦睡著 RC 就離線）。

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\install.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\install.ps1 -SyncDir "$env:OneDrive\ClaudeGuard" -AcceptBypass -DisableSleepOnAC
#>
[CmdletBinding()]
param(
    [string]$SyncDir = '',
    [string]$ProjectsRoot = '',
    [string]$MainDir = '',
    [ValidateSet('bypassPermissions', 'auto', 'acceptEdits', 'default', 'plan', 'dontAsk')]
    [string]$PermissionMode = 'bypassPermissions',
    [switch]$AcceptBypass,
    [switch]$NoDesktop,
    [switch]$NoRc,
    [switch]$NoElevated,
    [switch]$SkipFirstRun,
    [switch]$DisableSleepOnAC,
    [switch]$Yes,
    [switch]$ElevatedPart
)
$ErrorActionPreference = 'Stop'
$src = $PSScriptRoot
$guardHome = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
$pf = Join-Path $env:ProgramFiles 'ClaudeGuard'
$psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

# 一律用 Windows PowerShell 5.1（csc 編譯、排程工作 cmdlet 都以它為準）
if ($PSVersionTable.PSEdition -eq 'Core') {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    foreach ($k in $PSBoundParameters.Keys) {
        $v = $PSBoundParameters[$k]
        if ($v -is [System.Management.Automation.SwitchParameter]) { if ($v.IsPresent) { $a += "-$k" } }
        else { $a += @("-$k", [string]$v) }
    }
    & $psExe @a
    exit $LASTEXITCODE
}

# 共用工具（ConvertTo-ArgString、ConvertTo-HashDeep 等）
. (Join-Path $src 'guard.ps1') -Mode Lib

function Say {
    param([string]$Msg, [string]$Color = 'Gray')
    Write-Host $Msg -ForegroundColor $Color
}

function Confirm-Step {
    param([string]$Question, [bool]$Default = $true)
    if ($Yes) { return $Default }
    $suffix = '[y/N]'
    if ($Default) { $suffix = '[Y/n]' }
    $ans = Read-Host "$Question $suffix"
    if (-not $ans) { return $Default }
    return ($ans -match '^(y|yes|是|好)$')
}

# ── 提權部分（由下方以 RunAs 呼叫）─────────────────────────────────────
if ($ElevatedPart) {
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
    if ($DisableSleepOnAC) { & powercfg.exe /change standby-timeout-ac 0 | Out-Null }
    exit 0
}

Say '== 安裝 ClaudeGuard ==' Cyan

# ── 1. 檔案與 hiddenrun.exe ──────────────────────────────────────────────
New-Item -ItemType Directory -Path $guardHome -Force | Out-Null
foreach ($f in @('guard.ps1', 'hiddenrun.cs', 'elevated.ps1', 'install.ps1', 'uninstall.ps1', 'README.md', 'guard.example.json')) {
    $from = Join-Path $src $f
    $to = Join-Path $guardHome $f
    if ((Test-Path -LiteralPath $from) -and ([IO.Path]::GetFullPath($from) -ne [IO.Path]::GetFullPath($to))) { Copy-Item -LiteralPath $from -Destination $to -Force }
}
Get-ChildItem -LiteralPath $guardHome -File | Unblock-File -ErrorAction SilentlyContinue

$csc = $null
foreach ($fw in @('Framework64', 'FrameworkArm64', 'Framework')) {
    $c = Join-Path $env:WINDIR "Microsoft.NET\$fw\v4.0.30319\csc.exe"
    if (Test-Path -LiteralPath $c) { $csc = $c; break }
}
$exe = Join-Path $guardHome 'hiddenrun.exe'
$newExe = Join-Path $guardHome 'hiddenrun.new.exe'
Remove-Item -LiteralPath $newExe -Force -ErrorAction SilentlyContinue
Say '編譯 hiddenrun.exe ...'
if ($csc) {
    # /codepage:65001：原始碼是 UTF-8（含中文訊息），避免中文 Windows 以 Big5 讀取而編譯失敗
    $out = & $csc /nologo /codepage:65001 /target:winexe /optimize+ "/out:$newExe" (Join-Path $guardHome 'hiddenrun.cs') 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $newExe)) { Say ($out -join "`n") Red; throw '編譯 hiddenrun.exe 失敗' }
}
else {
    Add-Type -TypeDefinition ([IO.File]::ReadAllText((Join-Path $guardHome 'hiddenrun.cs'))) -OutputAssembly $newExe -OutputType WindowsApplication
}
$st = Start-Process -FilePath $newExe -ArgumentList 'selftest' -Wait -PassThru
if ($st.ExitCode -ne 0) { throw "hiddenrun.exe 自我測試失敗（結束碼 $($st.ExitCode)）" }
if (Test-Path -LiteralPath $exe) {
    # 執行中的 exe（RC 監督程式）不能覆蓋但可以改名；舊檔之後由巡檢清掉
    Move-Item -LiteralPath $exe -Destination (Join-Path $guardHome ('hiddenrun.old-' + (Get-Date -Format 'yyyyMMddHHmmss') + '.exe')) -Force
}
Move-Item -LiteralPath $newExe -Destination $exe -Force
Say "  OK：$exe" Green

# ── 2. 設定檔 ───────────────────────────────────────────────────────────
$cfgPath = Join-Path $guardHome 'guard.json'
$cfg = $null
if (Test-Path -LiteralPath $cfgPath) {
    try { $cfg = Read-JsonFile $cfgPath } catch { Say "guard.json 無法解析，將備份後重建：$($_.Exception.Message)" Yellow; Copy-Item $cfgPath "$cfgPath.bad" -Force }
}
if (-not ($cfg -is [hashtable])) { $cfg = @{} }
foreach ($k in @('Desktop', 'Rc')) { if (-not ($cfg[$k] -is [hashtable])) { $cfg[$k] = @{} } }

if ($SyncDir) { $cfg.SyncDir = $SyncDir }
elseif (-not $cfg.Contains('SyncDir')) {
    $guess = ''
    foreach ($v in @($env:OneDrive, $env:OneDriveConsumer, $env:OneDriveCommercial, (Join-Path $env:USERPROFILE 'Dropbox'))) {
        if ($v -and (Test-Path -LiteralPath $v)) { $guess = Join-Path $v 'ClaudeGuard'; break }
    }
    if ($guess -and (Confirm-Step "遠端指令與狀態放在 $guess？")) { $cfg.SyncDir = $guess }
    elseif ($Yes) { $cfg.SyncDir = $guess }
    else { $cfg.SyncDir = Read-Host '請輸入雲端同步資料夾中的目錄（留空 = 不用遠端指令）' }
}
if ($NoDesktop) { $cfg.Desktop.Enabled = $false }
if ($NoRc) { $cfg.Rc.Enabled = $false }
if ($ProjectsRoot) { $cfg.Rc.ProjectsRoot = $ProjectsRoot }
if (-not $cfg.Rc.ProjectsRoot) { $cfg.Rc.ProjectsRoot = Join-Path $env:USERPROFILE 'ClaudeProjects' }
if ($PSBoundParameters.ContainsKey('PermissionMode') -or -not $cfg.Rc.DefaultPermissionMode) { $cfg.Rc.DefaultPermissionMode = $PermissionMode }
$servers = @($cfg.Rc.Servers | Where-Object { $_ -is [hashtable] })
if ($servers.Count -eq 0) { $servers = @(@{ Name = 'main'; Dir = '' }) }
foreach ($s in $servers) {
    if ([string]$s.Name -eq 'main' -and $MainDir) { $s.Dir = $MainDir }
    $dir = [string]$s.Dir
    if (-not $dir) { $dir = [string]$cfg.Rc.ProjectsRoot }
    if ([IO.Path]::GetFullPath($dir).TrimEnd('\') -eq [IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\')) {
        Say "  RC 伺服器 $($s.Name) 不能放在使用者主目錄（信任設定不會被儲存），改用 $($cfg.Rc.ProjectsRoot)" Yellow
        $s.Dir = [string]$cfg.Rc.ProjectsRoot
    }
}
$cfg.Rc.Servers = $servers
New-Item -ItemType Directory -Path ([string]$cfg.Rc.ProjectsRoot) -Force | Out-Null
Write-TextAtomic -Path $cfgPath -Text (ConvertTo-Json -InputObject $cfg -Depth 10)
Say "  設定檔：$cfgPath" Green

# ── 3. Claude Code CLI、登入、免核准 ─────────────────────────────────────
$Script:Cfg = Get-DefaultConfig
Merge-Into -Base $Script:Cfg -Over $cfg
$cli = Find-ClaudeCli
if (-not $cfg.Rc.Contains('Enabled') -or $cfg.Rc.Enabled -ne $false) {
    if (-not $cli) {
        Say '找不到 Claude Code CLI（RC 伺服器需要它）。' Yellow
        if (Confirm-Step '現在用官方安裝程式安裝（irm https://claude.ai/install.ps1 | iex）？') {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            Invoke-RestMethod -Uri 'https://claude.ai/install.ps1' | Invoke-Expression
            $cli = Find-ClaudeCli
        }
    }
    if ($cli) {
        Say "  CLI：$cli" Green
        $auth = Get-AuthStatus $cli
        if ($auth.ok -ne $true) {
            Say "  CLI 尚未以 claude.ai 帳號登入（目前：$($auth.method)）。RC 只接受 claude.ai 訂閱登入。" Yellow
            if (Confirm-Step '現在登入（會開啟瀏覽器）？') { & $cli auth login }
        }
        else { Say '  CLI 已登入 claude.ai' Green }
    }
    else { Say '  略過 RC 相關設定；安裝 CLI 後重跑 install.ps1 即可。' Yellow }

    if ($cfg.Rc.DefaultPermissionMode -eq 'bypassPermissions') {
        $setPath = Join-Path $env:USERPROFILE '.claude\settings.json'
        $settings = $null
        $parseOk = $true
        if (Test-Path -LiteralPath $setPath) {
            try { $settings = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($setPath, [Text.Encoding]::UTF8)) }
            catch { $parseOk = $false; Say "  無法解析 $setPath（$($_.Exception.Message)），不會自動修改。" Yellow }
        }
        $already = $settings -and $settings.PSObject.Properties['skipDangerousModePermissionPrompt'] -and $settings.skipDangerousModePermissionPrompt -eq $true
        if (-not $already -and -not $parseOk) {
            Say '  請手動在 ~/.claude/settings.json 加上 "skipDangerousModePermissionPrompt": true，否則 RC 伺服器可能忽略免核准模式。' Yellow
        }
        elseif (-not $already) {
            Say '免核准模式（bypassPermissions）需要先接受一次風險確認；RC 伺服器沒有終端機可以回答。' Yellow
            Say '  接受後，RC 會話中的指令與檔案修改都不會再詢問（只有官方列為「任何模式都會詢問」的少數動作例外）。'
            if ($AcceptBypass -or (Confirm-Step '在 ~/.claude/settings.json 設定 skipDangerousModePermissionPrompt = true？')) {
                if (Test-Path -LiteralPath $setPath) { Copy-Item -LiteralPath $setPath -Destination ($setPath + '.bak-' + (Get-Date -Format 'yyyyMMddHHmmss')) -Force }
                if (-not $settings) { $settings = New-Object psobject }
                $settings | Add-Member -NotePropertyName 'skipDangerousModePermissionPrompt' -NotePropertyValue $true -Force
                Write-TextAtomic -Path $setPath -Text (ConvertTo-Json -InputObject $settings -Depth 50)
                Say '  已設定（原檔已備份）' Green
            }
            else { Say '  未設定：RC 伺服器可能會忽略免核准模式。可改用 -PermissionMode auto。' Yellow }
        }
    }
}

# ── 4. 提權小幫手 ─────────────────────────────────────────────────────────
if (-not $NoElevated) {
    $svcExists = [bool](Get-Service -Name 'CoworkVMService' -ErrorAction SilentlyContinue)
    $need = $svcExists -or $DisableSleepOnAC
    if ($need -and (Confirm-Step '安裝提權小幫手（用來停止卡住更新的 CoworkVMService；會跳出系統管理員確認）？')) {
        $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -ElevatedPart' -f (Join-Path $guardHome 'install.ps1')
        if ($DisableSleepOnAC) { $argLine += ' -DisableSleepOnAC' }
        try {
            $p = Start-Process -FilePath $psExe -Verb RunAs -Wait -PassThru -ArgumentList $argLine
            if ($p.ExitCode -eq 0) { Say '  提權小幫手已安裝' Green } else { Say "  提權小幫手安裝失敗（結束碼 $($p.ExitCode)）" Yellow }
        }
        catch { Say "  已取消：$($_.Exception.Message)" Yellow }
    }
}

# ── 5. 排程工作、RC 首次設定、啟動 ────────────────────────────────────────
$guard = Join-Path $guardHome 'guard.ps1'
Say '註冊排程工作 ...'
& $psExe -NoProfile -ExecutionPolicy Bypass -File $guard -Mode Setup
if ($LASTEXITCODE -eq 2) { Say '部分排程工作註冊失敗（見上方訊息），其餘功能照常。' Yellow }
elseif ($LASTEXITCODE -ne 0) { throw '註冊排程工作失敗，請看 logs\guard.log' }

if ($cli -and $cfg.Rc.Enabled -ne $false -and -not $SkipFirstRun) {
    Say ''
    Say 'RC 首次設定：每個 RC 伺服器會開一個新視窗，第一次要回答「Enable Remote Control? (y/n)」與「Trust ...? [y/N]」。' Cyan
    if (Confirm-Step '現在進行？（之後也可從開始功能表「ClaudeGuard RC 首次設定」執行）') {
        & $psExe -NoProfile -ExecutionPolicy Bypass -File $guard -Mode Setup -Command firstrun
    }
}
& $psExe -NoProfile -ExecutionPolicy Bypass -File $guard -Mode Setup -Command start

# ── 6. 開始功能表捷徑（失敗不影響守護功能）──────────────────────────────
try {
    $menu = Join-Path ([Environment]::GetFolderPath('Programs')) 'ClaudeGuard'
    New-Item -ItemType Directory -Path $menu -Force | Out-Null
    $ws = New-Object -ComObject WScript.Shell
    function New-Shortcut {
        param([string]$Name, [string]$Target, [string]$Arguments, [string]$Icon = 'shell32.dll,238')
        $lnk = $ws.CreateShortcut((Join-Path $menu "$Name.lnk"))
        $lnk.TargetPath = $Target
        $lnk.Arguments = $Arguments
        $lnk.WorkingDirectory = $guardHome
        $lnk.IconLocation = $Icon
        $lnk.Save()
    }
    $hidden = { param([string[]]$GuardArgs) ConvertTo-ArgString (@('run', '--', $psExe, '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $guard) + $GuardArgs) }
    New-Shortcut -Name 'ClaudeGuard 狀態' -Target (Join-Path $env:WINDIR 'notepad.exe') -Arguments ('"{0}"' -f (Join-Path $guardHome 'logs\status.txt')) -Icon 'shell32.dll,23'
    New-Shortcut -Name 'ClaudeGuard 立即完整檢查' -Target $exe -Arguments (& $hidden @('-Mode', 'Probe'))
    New-Shortcut -Name 'ClaudeGuard 暫停守護' -Target $exe -Arguments (& $hidden @('-Mode', 'Cmd', '-Command', 'pause')) -Icon 'shell32.dll,131'
    New-Shortcut -Name 'ClaudeGuard 恢復守護' -Target $exe -Arguments (& $hidden @('-Mode', 'Cmd', '-Command', 'resume')) -Icon 'shell32.dll,137'
    New-Shortcut -Name '關閉 Claude 並保持關閉' -Target $exe -Arguments (& $hidden @('-Mode', 'Cmd', '-Command', 'desktop-off')) -Icon 'shell32.dll,27'
    New-Shortcut -Name '開啟 Claude（恢復守護）' -Target $exe -Arguments (& $hidden @('-Mode', 'Cmd', '-Command', 'desktop-on')) -Icon 'shell32.dll,137'
    New-Shortcut -Name 'ClaudeGuard RC 首次設定' -Target $psExe -Arguments (ConvertTo-ArgString @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guard, '-Mode', 'Setup', '-Command', 'firstrun'))
    New-Shortcut -Name 'ClaudeGuard 診斷報告' -Target $psExe -Arguments (ConvertTo-ArgString @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', $guard, '-Mode', 'Diag'))
    New-Shortcut -Name '移除 ClaudeGuard' -Target $psExe -Arguments (ConvertTo-ArgString @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $guardHome 'uninstall.ps1'))) -Icon 'shell32.dll,31'
}
catch { Say "建立開始功能表捷徑失敗（不影響守護）：$($_.Exception.Message)" Yellow }

# ── 完成 ────────────────────────────────────────────────────────────────
$syncHost = ''
if ($cfg.SyncDir) { $syncHost = Join-Path ([string]$cfg.SyncDir) $env:COMPUTERNAME }
Say ''
Say '== 完成 ==' Green
Say "狀態檔（本機）：$(Join-Path $guardHome 'logs\status.txt')"
if ($syncHost) {
    Say "手機看狀態：$(Join-Path $syncHost 'status.txt')"
    Say "手機下指令：在 $(Join-Path $syncHost 'inbox') 建立名為 restart、probe、pause… 的檔案或資料夾"
}
Say '建議：第一天看一下 logs\guard.log，確認 Desktop 更新的 log 字串與 RC 端對端測試結果（見 README 校準清單）。'
