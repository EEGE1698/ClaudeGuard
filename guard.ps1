#Requires -Version 5.1
<#
.SYNOPSIS
  ClaudeGuard：守護 Claude Desktop 與 Claude Code Remote Control（RC）。

.DESCRIPTION
  平常沒有常駐程式；由工作排程器在需要時喚醒：
    Patrol  每 20 分鐘巡檢
    Event   登入、解鎖、遠端桌面連線、睡眠喚醒
    Crash   claude.exe 當掉或無回應（事件記錄 1000/1002）
    Cmd     雲端同步資料夾 inbox 有指令時（由 hiddenrun gate 觸發）
  發現異常就進入修復迴圈，直到 Desktop 與所有 RC 伺服器連續兩輪檢查通過、或收到 pause。
  RC 伺服器（claude remote-control）由 hiddenrun exec 監督，與 Desktop 的更新週期脫鉤。

.PARAMETER Mode
  Patrol | Event | Crash | Cmd | Probe | Diag | Status | Setup | Check | Debug | Lib
  Check  逐項檢查（排程、設定、Claude 檔案、RC 連線…）；加 -Fix 會自動修復並再檢查
  Debug  打包除錯報告（遮蔽 token 與 email）
.PARAMETER Command
  Cmd 模式下直接執行的指令（例如 pause、restart-rc、newproj-demo）；Setup 模式的子指令（firstrun、start、tasks）。
.PARAMETER GuardHome
  資料目錄，預設 %LOCALAPPDATA%\ClaudeGuard。
.PARAMETER DryRun
  只記錄會做什麼，不實際動作。
.PARAMETER Fix
  Check 模式：發現問題時自動修復（需要人操作的步驟會在視窗中引導），修完再檢查，直到全部正常或逾時。
.PARAMETER WaitMin
  Check -Fix 最多花幾分鐘等 RC 恢復（預設 10）。
.PARAMETER Yes
  Check -Fix：一般問題一律回答「是」（免核准模式這類安全相關的同意不受影響，仍需本人確認）。

.NOTES
  版本 0.3.0。需 Windows PowerShell 5.1（Windows 10/11 內建）。
#>
[CmdletBinding()]
param(
    [ValidateSet('Patrol', 'Event', 'Crash', 'Cmd', 'Probe', 'Diag', 'Status', 'Setup', 'Check', 'Debug', 'Lib')]
    [string]$Mode = 'Patrol',
    [string]$Command = '',
    [string]$GuardHome = '',
    [switch]$DryRun,
    [switch]$Fix,
    [switch]$Yes,
    [int]$WaitMin = 10
)

$ErrorActionPreference = 'Stop'
$Script:GuardVersion = '0.3.0'
$Script:Interactive = [Environment]::UserInteractive -and ($Host.Name -eq 'ConsoleHost') -and ($Mode -in @('Diag', 'Status', 'Setup', 'Probe'))
$Script:Console = [Environment]::UserInteractive -and ($Host.Name -eq 'ConsoleHost') -and ($Mode -in @('Diag', 'Status', 'Setup', 'Probe', 'Check', 'Debug'))
$Script:ForceProbe = ($Mode -eq 'Probe')
$Script:LastRcLaunchAt = [int64]0
$Script:ConnCache = $null
$Script:Incident = $false
$Script:LogFile = $null

#region ── 常數 ──────────────────────────────────────────────────────────────

# Desktop 版本（例如 2.37337.1）；排除 Chrome/Electron 之類四段或前後接數字的版本
$Script:DesktopVersionRegex = '(?<![\d.])(\d{1,2}\.\d{3,6}\.\d{1,3})(?:\.\d+)?(?![\d.])'
$Script:SessionUrlRegex = 'https://claude\.ai/code/((?:session|cse)_[A-Za-z0-9]{8,})'
$Script:EstablishedRegex = 'ESTAB|HERGESTELLT|TABLI|ESTABLEC|STABIL|已建立|已連線|確立'
$Script:CmdNameRegex = '^(newproj|stopproj|startproj|rc-on|rc-off|restart-rc)-([a-z0-9][a-z0-9_-]{0,39})$'
$Script:SimpleCommands = @('status', 'diag', 'probe', 'restart', 'restart-desktop', 'restart-rc', 'force', 'update',
    'cliupdate', 'deep', 'deep-force', 'pause', 'resume', 'desktop-off', 'desktop-on', 'listproj',
    'check', 'debug', 'debug-on', 'debug-off')
$Script:CommandAliases = @{
    '重啟' = 'restart'; '重新啟動' = 'restart'; '暫停' = 'pause'; '恢復' = 'resume'; '狀態' = 'status'
    '測試' = 'probe'; '探測' = 'probe'; '診斷' = 'diag'; '更新' = 'update'; '強制重啟' = 'force'
    '檢查' = 'check'; '除錯' = 'debug'
}
# 使用者自己的設定檔（只讀；絕不整檔重寫）
$Script:ClaudeBypassKey = 'skipDangerousModePermissionPrompt'
$Script:DebugDefaultMin = 120

# RC 伺服器輸出中「需要你處理」的訊息（重啟也沒用的類型）
$Script:RcFatal = @(
    @{ Re = 'Workspace not trusted|Trust .+\? \[y/N\]'; Code = 'trust'; Hint = '這個資料夾尚未信任：執行開始功能表「ClaudeGuard RC 首次設定」，或在該資料夾執行一次 claude 並選擇信任' }
    @{ Re = 'Enable Remote Control\?'; Code = 'consent'; Hint = '尚未同意 Remote Control：執行開始功能表「ClaudeGuard RC 首次設定」並回答 y' }
    @{ Re = 'must be logged in|requires a claude\.ai subscription|requires claude\.ai subscription auth|full-scope login token|could not verify the signed-in account|Unable to determine your organization'; Code = 'login'; Hint = '登入失效：在本機執行 claude auth login（選 claude.ai）' }
    @{ Re = "isn't enabled for this account|not yet enabled for your account"; Code = 'account'; Hint = '帳號未開放 Remote Control：執行 claude auth logout 再 claude auth login' }
    @{ Re = 'requires Trusted Devices for Remote Control|device is not enrolled'; Code = 'trusted-device'; Hint = '組織要求「受信任裝置」，這台電腦尚未登記：在本機執行 claude，輸入 /login 重新登入（登記會在登入時自動完成，沒有另外的指令）' }
    @{ Re = 'session expired for trusted-device check'; Code = 'trusted-expired'; Hint = '登入已超過 18 小時，受信任裝置檢查失敗：在本機 claude 內輸入 /login，或在 claude.ai／手機 App 跳出 Face ID／Touch ID／Windows Hello／通行密鑰提示時確認。要無人值守運作，建議關閉「Require trusted devices」' }
    @{ Re = 'disabled by your organization|turned off by your organization'; Code = 'policy'; Hint = '組織政策關閉了 Remote Control' }
    @{ Re = 'requires feature-flag evaluation|only available when using Claude via api\.anthropic\.com'; Code = 'env'; Hint = '環境變數擋住 RC：檢查 ~/.claude/settings.json 的 env 區塊（DISABLE_GROWTHBOOK、ANTHROPIC_BASE_URL 等）' }
    @{ Re = 'Bypass permissions was requested at launch and ignored|skipDangerousModePermissionPrompt'; Code = 'bypass'; Hint = '免核准模式未生效：在 ~/.claude/settings.json 設定 "skipDangerousModePermissionPrompt": true（執行 Check-ClaudeGuard.cmd 並同意，可代為設定）' }
    @{ Re = 'unknown option|error: unknown|Unknown argument|not carried over to the sessions'; Code = 'args'; Hint = '目前 CLI 不支援某個參數：檢查 guard.json 的 Rc.ExtraArgs，或執行 cliupdate' }
)
$Script:RcUpdateNeededRegex = 'unexpected server response|is out of date|Run `?claude update'
# RC 伺服器的啟動方式，依序自動嘗試：
#   pipe       stdin 立即 EOF、輸出導向檔案（預設，等同服務管理員的 /dev/null）
#   pipe-keep  stdin 保持開啟（若 CLI 一讀到 EOF 就結束）
#   console    conhost --headless 給真正的主控台（若 CLI 需要終端機）；輸出不收集，改看 debug log
$Script:LaunchModes = @('pipe', 'pipe-keep', 'console')
$Script:SupervisorStartMarker = '=== [start]'
# 多台 RC 伺服器相隔至少這麼多秒啟動（同時寫 ~/.claude.json 會互相干擾）
$Script:RcLaunchGapSec = 20

#endregion

#region ── 基本工具 ─────────────────────────────────────────────────────────

function Get-UnixNow {
    return [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

function Format-Ts {
    param([object]$Ts, [string]$Fmt = 'MM-dd HH:mm')
    if ($null -eq $Ts -or [int64]$Ts -le 0) { return '-' }
    return [DateTimeOffset]::FromUnixTimeSeconds([int64]$Ts).ToLocalTime().ToString($Fmt)
}

function Format-Age {
    param([object]$Ts)
    if ($null -eq $Ts -or [int64]$Ts -le 0) { return '-' }
    $s = (Get-UnixNow) - [int64]$Ts
    if ($s -lt 0) { $s = 0 }
    if ($s -lt 90) { return "$s 秒前" }
    if ($s -lt 5400) { return ('{0} 分鐘前' -f [int]($s / 60)) }
    if ($s -lt 172800) { return ('{0} 小時前' -f [int]($s / 3600)) }
    return ('{0} 天前' -f [int]($s / 86400))
}

function Get-Val {
    param($Dict, [string]$Key, $Default = $null)
    if ($null -ne $Dict -and $Dict -is [System.Collections.IDictionary] -and $Dict.Contains($Key)) {
        $v = $Dict[$Key]
        if ($null -ne $v) { return $v }
    }
    return $Default
}

function Format-Val {
    param($V)
    if ($null -eq $V -or [string]$V -eq '') { return '-' }
    return [string]$V
}

function Get-SubDict {
    param([System.Collections.IDictionary]$Dict, [string]$Key)
    if (-not $Dict.Contains($Key) -or -not ($Dict[$Key] -is [System.Collections.IDictionary])) { $Dict[$Key] = @{} }
    return $Dict[$Key]
}

function ConvertTo-HashDeep {
    param($Obj)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [string]) { return $Obj }
    if ($Obj -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in @($Obj.Keys)) { $h[[string]$k] = ConvertTo-HashDeep $Obj[$k] }
        return $h
    }
    if ($Obj -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $Obj.PSObject.Properties) { $h[$p.Name] = ConvertTo-HashDeep $p.Value }
        return $h
    }
    if ($Obj -is [System.Collections.IEnumerable]) {
        $list = New-Object System.Collections.ArrayList
        foreach ($i in $Obj) { [void]$list.Add((ConvertTo-HashDeep $i)) }
        return , $list.ToArray()
    }
    return $Obj
}

function Merge-Into {
    param([hashtable]$Base, [hashtable]$Over)
    foreach ($k in @($Over.Keys)) {
        $ov = $Over[$k]
        if ($Base.Contains($k) -and $Base[$k] -is [hashtable] -and $ov -is [hashtable]) { Merge-Into -Base $Base[$k] -Over $ov }
        else { $Base[$k] = $ov }
    }
}

function Read-JsonFile {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $txt = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($txt)) { return $null }
    return ConvertTo-HashDeep (ConvertFrom-Json -InputObject $txt)
}

# 原子寫入：先寫同資料夾的暫存檔，再替換。
# -NoDeleteFallback：替換失敗時保留原檔不動並丟出例外（用於別人的檔案，例如 ~/.claude/settings.json）；
#                    預設（自己的檔案）替換失敗時退回「刪掉再搬」
function Write-TextAtomic {
    param([string]$Path, [string]$Text, [switch]$Bom, [switch]$NoDeleteFallback)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $enc = New-Object System.Text.UTF8Encoding($Bom.IsPresent)
    $tmp = $Path + '.tmp'
    [IO.File]::WriteAllText($tmp, $Text, $enc)
    if (Test-Path -LiteralPath $Path) {
        try { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
        catch {
            if ($NoDeleteFallback) {
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                throw
            }
            Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
            [IO.File]::Move($tmp, $Path)
        }
    }
    else { [IO.File]::Move($tmp, $Path) }
}

# 以「允許別的程式同時讀寫、刪除」的方式讀整個文字檔（不擋住 Claude 寫它自己的檔案）。
# 回傳 @{ Text; Bom }；檔案不存在回傳 $null
function Read-TextShared {
    param([string]$Path, [int]$MaxMB = 64)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        if ($fs.Length -gt [int64]$MaxMB * 1MB) { throw "檔案過大（$([int]($fs.Length / 1MB)) MB）：$Path" }
        $buf = New-Object byte[] ([int]$fs.Length)
        $read = 0
        while ($read -lt $buf.Length) {
            $n = $fs.Read($buf, $read, $buf.Length - $read)
            if ($n -le 0) { break }
            $read += $n
        }
    }
    finally { $fs.Dispose() }
    $bom = ($read -ge 3 -and $buf[0] -eq 0xEF -and $buf[1] -eq 0xBB -and $buf[2] -eq 0xBF)
    $start = 0
    if ($bom) { $start = 3 }
    return @{ Text = (New-Object System.Text.UTF8Encoding($false)).GetString($buf, $start, $read - $start); Bom = $bom }
}

function Write-JsonFile {
    param([string]$Path, $Obj)
    Write-TextAtomic -Path $Path -Text (ConvertTo-Json -InputObject $Obj -Depth 30)
}

function Write-GuardLog {
    param([ValidateSet('INFO', 'WARN', 'ERROR', 'ACT', 'DEBUG')][string]$Level, [string]$Msg)
    $line = '{0} [{1}] [{2}] {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Script:Mode, $Msg
    if ($Script:Interactive) { Write-Host $line }
    if (-not $Script:LogFile) { return }
    for ($i = 0; $i -lt 5; $i++) {
        try {
            $fi = New-Object IO.FileInfo $Script:LogFile
            if ($fi.Exists -and $fi.Length -gt 2MB) { Move-Item -LiteralPath $Script:LogFile -Destination ($Script:LogFile + '.1') -Force }
            [IO.File]::AppendAllText($Script:LogFile, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
            return
        }
        catch { Start-Sleep -Milliseconds 150 }
    }
}

function Add-GuardEvent {
    param([string]$Msg)
    Write-GuardLog -Level INFO -Msg ('事件：' + $Msg)
    if (-not $Script:State) { return }
    $ev = @(Get-Val $Script:State 'events' @())
    $ev += , @{ at = (Get-UnixNow); msg = $Msg }
    if ($ev.Count -gt 15) { $ev = $ev[($ev.Count - 15)..($ev.Count - 1)] }
    $Script:State.events = $ev
}

function Test-DryRun {
    param([string]$What)
    if ($Script:DryRunEffective) {
        Write-GuardLog -Level ACT -Msg "[DRYRUN] 會執行：$What"
        return $true
    }
    return $false
}

function ConvertTo-QuotedArg {
    param([string]$A)
    if ($null -eq $A) { $A = '' }
    if ($A.Length -gt 0 -and $A.IndexOfAny([char[]]@(' ', "`t", "`n", "`v", '"')) -lt 0) { return $A }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $i = 0
    while ($true) {
        $bs = 0
        while ($i -lt $A.Length -and $A[$i] -eq '\') { $i++; $bs++ }
        if ($i -ge $A.Length) { [void]$sb.Append(('\' * ($bs * 2))); break }
        if ($A[$i] -eq '"') { [void]$sb.Append(('\' * ($bs * 2 + 1))); [void]$sb.Append('"') }
        else { [void]$sb.Append(('\' * $bs)); [void]$sb.Append($A[$i]) }
        $i++
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function ConvertTo-ArgString {
    param([string[]]$Arguments)
    if (-not $Arguments) { return '' }
    return (@($Arguments | ForEach-Object { ConvertTo-QuotedArg $_ }) -join ' ')
}

function ConvertTo-NormVersion {
    param([string]$S)
    if (-not $S) { return $null }
    $m = [regex]::Match($S, '(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:\.(\d+))?')
    if (-not $m.Success) { return $null }
    $n = @(0, 0, 0, 0)
    for ($i = 1; $i -le 4; $i++) {
        if ($m.Groups[$i].Success) {
            $v = 0
            if ([int]::TryParse($m.Groups[$i].Value, [ref]$v)) { $n[$i - 1] = $v }
        }
    }
    return New-Object System.Version($n[0], $n[1], $n[2], $n[3])
}

# 回傳 -1 / 0 / 1；任一方無法解析時回傳 $null
function Compare-Ver {
    param([string]$A, [string]$B, [int]$Parts = 3)
    $va = ConvertTo-NormVersion $A
    $vb = ConvertTo-NormVersion $B
    if ($null -eq $va -or $null -eq $vb) { return $null }
    $xa = @($va.Major, $va.Minor, $va.Build, $va.Revision)
    $xb = @($vb.Major, $vb.Minor, $vb.Build, $vb.Revision)
    for ($i = 0; $i -lt $Parts; $i++) {
        if ($xa[$i] -lt $xb[$i]) { return -1 }
        if ($xa[$i] -gt $xb[$i]) { return 1 }
    }
    return 0
}

function Select-MaxVersion {
    param([string[]]$Versions)
    $best = ''
    foreach ($v in @($Versions)) {
        if (-not $v) { continue }
        if (-not $best -or (Compare-Ver $v $best 4) -gt 0) { $best = $v }
    }
    return $best
}

function Invoke-Exe {
    param(
        [string]$File,
        [string[]]$Arguments = @(),
        [int]$TimeoutSec = 60,
        [string]$WorkDir = '',
        [switch]$CleanEnv,
        [hashtable]$Env
    )
    $res = @{ Code = -1; Out = ''; Err = ''; TimedOut = $false }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $ext = [IO.Path]::GetExtension($File).ToLowerInvariant()
    if ($ext -eq '.cmd' -or $ext -eq '.bat') {
        $psi.FileName = Join-Path $env:WINDIR 'System32\cmd.exe'
        $inner = (ConvertTo-QuotedArg $File)
        if ($Arguments) { $inner += ' ' + (ConvertTo-ArgString $Arguments) }
        $psi.Arguments = '/d /s /c "' + $inner + '"'
    }
    else {
        $psi.FileName = $File
        $psi.Arguments = ConvertTo-ArgString $Arguments
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    if ($WorkDir) { $psi.WorkingDirectory = $WorkDir }
    if ($CleanEnv) {
        foreach ($v in @($Script:Cfg.Rc.UnsetEnv)) { if ($v -and $psi.EnvironmentVariables.ContainsKey($v)) { $psi.EnvironmentVariables.Remove($v) } }
        $psi.EnvironmentVariables['NO_COLOR'] = '1'
    }
    if ($Env) { foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = [string]$Env[$k] } }
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { [void]$p.Start() }
    catch { $res.Err = $_.Exception.Message; Write-GuardDebug "執行失敗：$File $($psi.Arguments) → $($res.Err)"; return $res }
    try { $p.StandardInput.Close() } catch { }
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $exited = $p.WaitForExit([Math]::Max(1, $TimeoutSec) * 1000)
    if (-not $exited) {
        $res.TimedOut = $true
        try { & (Join-Path $env:WINDIR 'System32\taskkill.exe') /PID $p.Id /T /F 2>&1 | Out-Null } catch { }
    }
    else {
        $p.WaitForExit()
        $res.Code = $p.ExitCode
    }
    try { if ($outTask.Wait(5000)) { $res.Out = [string]$outTask.Result } } catch { }
    try { if ($errTask.Wait(5000)) { $res.Err = [string]$errTask.Result } } catch { }
    Write-GuardDebug "執行：$File $($psi.Arguments) → 結束碼 $($res.Code)$(if ($res.TimedOut) { '（逾時）' })　$($sw.ElapsedMilliseconds) ms"
    return $res
}

# 執行 hiddenrun.exe 並回傳結束碼：-1 檔案不存在；-2 無法啟動（常見原因：被防毒隔離，原因放在 $Script:HelperError）；124 逾時
function Invoke-Helper {
    param([string[]]$Arguments, [int]$TimeoutSec = 60)
    $Script:HelperError = ''
    if (-not (Test-Path -LiteralPath $Script:P.Helper)) { return -1 }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Script:P.Helper
    $psi.Arguments = ConvertTo-ArgString $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = $null
    try { $p = [System.Diagnostics.Process]::Start($psi) }
    catch {
        $Script:HelperError = $_.Exception.Message
        Write-GuardLog -Level ERROR -Msg "無法執行 hiddenrun.exe（$($Arguments -join ' ')）：$($_.Exception.Message)"
        return -2
    }
    Write-GuardDebug "hiddenrun $($Arguments -join ' ')"
    if (-not $p.WaitForExit($TimeoutSec * 1000)) { return 124 }
    return $p.ExitCode
}

function Test-PidAlive {
    param([int]$ProcId)
    if ($ProcId -le 0) { return $false }
    $p = Get-Process -Id $ProcId -ErrorAction SilentlyContinue
    return ($null -ne $p -and -not $p.HasExited)
}

function Wait-PidsExit {
    param([int[]]$Pids, [int]$Seconds)
    $until = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $until) {
        $alive = @($Pids | Where-Object { Test-PidAlive $_ })
        if ($alive.Count -eq 0) { return $true }
        Start-Sleep -Milliseconds 700
    }
    return (@($Pids | Where-Object { Test-PidAlive $_ }).Count -eq 0)
}

function Stop-PidTree {
    param([int]$ProcId, [switch]$Force)
    if (-not (Test-PidAlive $ProcId)) { return }
    $a = @('/PID', [string]$ProcId, '/T')
    if ($Force) { $a += '/F' }
    try { & (Join-Path $env:WINDIR 'System32\taskkill.exe') @a 2>&1 | Out-Null } catch { }
}

function Get-FreeGB {
    param([string]$Path)
    try {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path))
        $di = New-Object IO.DriveInfo($root)
        return [Math]::Round($di.AvailableFreeSpace / 1GB, 1)
    }
    catch { return 9999 }
}

function Test-Internet {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
    catch { }
    $resp = $null
    try {
        $req = [Net.HttpWebRequest]::Create('https://api.anthropic.com/')
        $req.Method = 'HEAD'
        $req.Timeout = 10000
        $req.AllowAutoRedirect = $false
        $resp = $req.GetResponse()
        return $true
    }
    catch [Net.WebException] {
        # 收到任何 HTTP 回應（含 404/401）都代表網路可達
        return ($null -ne $_.Exception.Response)
    }
    catch { return $false }
    finally { if ($resp) { $resp.Close() } }
}

# 這個 PID 現在還是「當初那個程序」嗎？Windows 會很快重用 PID，結束程序前一定要先比對建立時間。
# 查不到建立時間就回傳 $false：寧可不動，也不誤殺別的程式
function Test-ProcIdentity {
    param([int]$ProcId, $Created, [int]$ToleranceSec = 5)
    if ($ProcId -le 0 -or $null -eq $Created) { return $false }
    $p = Get-Process -Id $ProcId -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    try {
        if ($p.HasExited) { return $false }
        $started = [DateTime]$p.StartTime
    }
    catch { return $false }
    return ([Math]::Abs(($started - [DateTime]$Created).TotalSeconds) -le $ToleranceSec)
}

# 同上，但建立時間是 Unix 秒（監督程式的 runfile 記的是它啟動子程序的時間）
function Test-ProcStartedUnix {
    param([int]$ProcId, [int64]$Unix, [int]$ToleranceSec = 30)
    if ($Unix -le 0) { return $false }
    $created = [DateTimeOffset]::FromUnixTimeSeconds($Unix).LocalDateTime
    return (Test-ProcIdentity -ProcId $ProcId -Created $created -ToleranceSec $ToleranceSec)
}

#endregion

#region ── DEBUG 記錄 ───────────────────────────────────────────────────────

function Test-DebugActive {
    if (-not $Script:State -or -not ($Script:State.guard -is [System.Collections.IDictionary])) { return $false }
    $until = 0
    try { $until = [int64](Get-Val $Script:State.guard 'debugUntil' 0) } catch { return $false }
    return ($until -gt (Get-UnixNow))
}

# 只有 debug 開著（debug-on 指令或 -Mode Debug）才寫；平常不產生任何額外記錄
function Write-GuardDebug {
    param([string]$Msg)
    if (Test-DebugActive) { Write-GuardLog -Level DEBUG -Msg $Msg }
}

function Set-DebugMode {
    param([bool]$On, [int]$Minutes = 0)
    if ($Minutes -le 0) { $Minutes = $Script:DebugDefaultMin }
    if ($On) {
        $Script:State.guard.debugUntil = (Get-UnixNow) + $Minutes * 60
        Write-GuardLog -Level INFO -Msg "DEBUG 記錄已開啟，$Minutes 分鐘後自動關閉"
        return "DEBUG 記錄已開啟（$Minutes 分鐘，到 $(Format-Ts $Script:State.guard.debugUntil 'HH:mm')）"
    }
    $Script:State.guard.debugUntil = 0
    return 'DEBUG 記錄已關閉'
}

#endregion

#region ── 使用者設定檔的最小修改（只動一個頂層鍵，其餘位元組不變）────────────

function Skip-JsonWs {
    param([string]$S, [int]$I)
    while ($I -lt $S.Length -and [char]::IsWhiteSpace($S[$I])) { $I++ }
    return $I
}

# 從索引 I 起略過一個 JSON 值，回傳值結束後的索引；格式不對回傳 -1
function Skip-JsonValue {
    param([string]$S, [int]$I)
    $n = $S.Length
    if ($I -ge $n) { return -1 }
    $c = $S[$I]
    if ($c -eq '"') {
        $I++
        while ($I -lt $n) {
            $ch = $S[$I]
            if ($ch -eq '\') { $I += 2; continue }
            if ($ch -eq '"') { return $I + 1 }
            $I++
        }
        return -1
    }
    if ($c -eq '{' -or $c -eq '[') {
        $depth = 0
        while ($I -lt $n) {
            $ch = $S[$I]
            if ($ch -eq '"') {
                $I = Skip-JsonValue $S $I
                if ($I -lt 0) { return -1 }
                continue
            }
            if ($ch -eq '{' -or $ch -eq '[') { $depth++ }
            elseif ($ch -eq '}' -or $ch -eq ']') {
                $depth--
                if ($depth -eq 0) { return $I + 1 }
            }
            $I++
        }
        return -1
    }
    $j = $I
    while ($j -lt $n -and ",}] `t`r`n".IndexOf($S[$j]) -lt 0) { $j++ }
    if ($j -eq $I) { return -1 }
    return $j
}

# 根物件的頂層鍵位置：@{ ok; reason; open; close; keys = @(@{ Name; KeyStart; ValueStart; ValueEnd }) }
function Get-JsonTopLevelMap {
    param([string]$Json)
    $r = @{ ok = $false; reason = ''; open = -1; close = -1; keys = (New-Object System.Collections.Generic.List[object]) }
    $n = $Json.Length
    $i = 0
    if ($n -gt 0 -and $Json[0] -eq [char]0xFEFF) { $i = 1 }
    $i = Skip-JsonWs $Json $i
    if ($i -ge $n -or $Json[$i] -ne '{') { $r.reason = '根不是物件'; return $r }
    $r.open = $i
    $i = Skip-JsonWs $Json ($i + 1)
    if ($i -lt $n -and $Json[$i] -eq '}') { $r.close = $i; $r.ok = $true; return $r }
    while ($true) {
        $i = Skip-JsonWs $Json $i
        if ($i -ge $n -or $Json[$i] -ne '"') { $r.reason = "位置 $i 應為鍵名"; return $r }
        $ks = $i
        $ke = Skip-JsonValue $Json $i
        if ($ke -lt 0) { $r.reason = '字串沒有結尾'; return $r }
        $name = $Json.Substring($ks + 1, $ke - $ks - 2)
        $i = Skip-JsonWs $Json $ke
        if ($i -ge $n -or $Json[$i] -ne ':') { $r.reason = "位置 $i 缺少冒號"; return $r }
        $i = Skip-JsonWs $Json ($i + 1)
        $vs = $i
        $ve = Skip-JsonValue $Json $i
        if ($ve -lt 0) { $r.reason = "位置 $i 的值格式錯誤"; return $r }
        [void]$r.keys.Add(@{ Name = $name; KeyStart = $ks; ValueStart = $vs; ValueEnd = $ve })
        $i = Skip-JsonWs $Json $ve
        if ($i -ge $n) { $r.reason = '物件沒有結尾'; return $r }
        if ($Json[$i] -eq ',') { $i++; continue }
        if ($Json[$i] -eq '}') { $r.close = $i; $r.ok = $true; return $r }
        $r.reason = "位置 $i 應為 , 或 }"
        return $r
    }
}

# 讀頂層布林鍵：'true' | 'false' | 'absent' | 'other' | 'invalid'
function Get-JsonTopLevelBool {
    param([string]$Json, [string]$Key)
    $map = Get-JsonTopLevelMap $Json
    if (-not $map.ok) { return 'invalid' }
    $hit = $null
    foreach ($k in $map.keys) { if ($k.Name -ceq $Key) { $hit = $k } }
    if (-not $hit) { return 'absent' }
    $v = $Json.Substring($hit.ValueStart, $hit.ValueEnd - $hit.ValueStart)
    if ($v -ceq 'true') { return 'true' }
    if ($v -ceq 'false') { return 'false' }
    return 'other'
}

# 設定頂層布林鍵。只改動必要的位元組：
#   鍵不存在 → 在根物件的 { 後面插入一行；鍵存在 → 只把 true/false 這個字換掉
# 回傳 @{ ok; changed; text; reason }。改完會驗證：
#   ① 仍是合法 JSON ② 該鍵是指定值 ③ 其他頂層鍵一個不少 ④ 拿掉插入的片段後與原文逐字相同
function Set-JsonTopLevelBool {
    param([string]$Json, [string]$Key, [bool]$Value)
    $res = @{ ok = $false; changed = $false; text = $Json; reason = '' }
    $lit = 'false'
    if ($Value) { $lit = 'true' }
    $map = Get-JsonTopLevelMap $Json
    if (-not $map.ok) { $res.reason = "不是可修改的 JSON 物件（$($map.reason)）"; return $res }
    $before = $null
    try { $before = ConvertFrom-Json -InputObject $Json -ErrorAction Stop }
    catch { $res.reason = "JSON 解析失敗：$($_.Exception.Message)"; return $res }
    $hit = $null
    foreach ($k in $map.keys) { if ($k.Name -ceq $Key) { $hit = $k } }
    $new = ''
    $restore = $null    # 驗證用：從新文字還原成原文的方法
    if ($hit) {
        $cur = $Json.Substring($hit.ValueStart, $hit.ValueEnd - $hit.ValueStart)
        if ($cur -ceq $lit) { $res.ok = $true; return $res }
        if ($cur -cne 'true' -and $cur -cne 'false') { $res.reason = "$Key 目前的值是 $cur（不是 true/false），不自動修改"; return $res }
        $new = $Json.Substring(0, $hit.ValueStart) + $lit + $Json.Substring($hit.ValueEnd)
        $vs = $hit.ValueStart
        $restore = { param($t) $t.Substring(0, $vs) + $cur + $t.Substring($vs + $lit.Length) }
    }
    else {
        $nl = "`n"
        if ($Json.Contains("`r`n")) { $nl = "`r`n" }
        if ($map.keys.Count -eq 0) {
            # 空物件：整個 {...} 換成一行一個鍵
            $ins = '{' + $nl + '  "' + $Key + '": ' + $lit + $nl + '}'
            $oldSpan = $Json.Substring($map.open, $map.close - $map.open + 1)
            $new = $Json.Substring(0, $map.open) + $ins + $Json.Substring($map.close + 1)
            $o = $map.open
            $restore = { param($t) $t.Substring(0, $o) + $oldSpan + $t.Substring($o + $ins.Length) }
        }
        else {
            $first = $map.keys[0].KeyStart
            $gap = $Json.Substring($map.open + 1, $first - $map.open - 1)
            $sep = ' '
            if ($gap.Length -eq 0) { $sep = '' }
            $ins = $gap + '"' + $Key + '":' + $sep + $lit + ','
            $at = $map.open + 1
            $new = $Json.Substring(0, $at) + $ins + $Json.Substring($at)
            $restore = { param($t) $t.Remove($at, $ins.Length) }
        }
    }
    # 驗證
    $after = $null
    try { $after = ConvertFrom-Json -InputObject $new -ErrorAction Stop }
    catch { $res.reason = "修改後的 JSON 解析失敗，已放棄：$($_.Exception.Message)"; return $res }
    $got = $after.PSObject.Properties[$Key]
    if (-not $got -or $got.Value -isnot [bool] -or [bool]$got.Value -ne $Value) { $res.reason = "修改後 $Key 不是預期的值，已放棄（檔案內可能有重複的鍵）"; return $res }
    $namesBefore = @($before.PSObject.Properties | ForEach-Object { $_.Name })
    $namesAfter = @($after.PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($nm in $namesBefore) { if ($namesAfter -cnotcontains $nm) { $res.reason = "修改後遺失鍵 $nm，已放棄"; return $res } }
    if ((& $restore $new) -cne $Json) { $res.reason = '修改前後差異超出預期，已放棄'; return $res }
    $res.ok = $true
    $res.changed = $true
    $res.text = $new
    return $res
}

function Get-ClaudeSettingsPath {
    return (Join-Path (Join-Path $env:USERPROFILE '.claude') 'settings.json')
}

# Claude Desktop 自己的設定檔（只讀）
function Get-DesktopConfigPath {
    return (Join-Path (Join-Path $env:APPDATA 'Claude') 'claude_desktop_config.json')
}

# 備份放在 ClaudeGuard 自己的資料夾（不在 ~/.claude 留任何多餘檔案）
function Get-ConfigBackupDir {
    $h = $Script:P.Home
    if (-not $h) { $h = Join-Path $env:LOCALAPPDATA 'ClaudeGuard' }
    return (Join-Path $h 'backup-config')
}

function Protect-BackupDir {
    param([string]$Dir)
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
    try {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $null = & (Join-Path $env:WINDIR 'System32\icacls.exe') $Dir '/inheritance:r' '/grant:r' "*${sid}:(OI)(CI)F" '/grant:r' '*S-1-5-18:(OI)(CI)F' 2>&1
    }
    catch { }
}

# 在 ~/.claude/settings.json 設定一個頂層布林鍵。回傳 @{ ok; changed; reason; backup }
#   - 檔案不存在 → 建立只含這個鍵的新檔
#   - 解析不了 → 不動，回報原因
#   - 其餘情況 → 最小修改、先備份、原子替換（失敗時原檔原封不動）、寫完再讀回確認
function Set-ClaudeSettingBool {
    param([string]$Key, [bool]$Value, [string]$Path = '')
    $res = @{ ok = $false; changed = $false; reason = ''; backup = '' }
    if (-not $Path) { $Path = Get-ClaudeSettingsPath }
    $lit = 'false'
    if ($Value) { $lit = 'true' }
    try {
        $cur = Read-TextShared $Path 8
        if ($null -eq $cur) {
            $dir = Split-Path -Parent $Path
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Write-TextAtomic -Path $Path -Text ("{`n  `"$Key`": $lit`n}`n") -NoDeleteFallback
            $res.ok = $true; $res.changed = $true
            return $res
        }
        $fi = Get-Item -LiteralPath $Path -Force
        if (($fi.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $res.reason = "$Path 是符號連結或連接點，不自動修改（請手動加入 `"$Key`": $lit）"; return $res }
        $r = Set-JsonTopLevelBool -Json $cur.Text -Key $Key -Value $Value
        if (-not $r.ok) { $res.reason = $r.reason; return $res }
        if (-not $r.changed) { $res.ok = $true; return $res }
        $bk = Get-ConfigBackupDir
        Protect-BackupDir $bk
        $res.backup = Join-Path $bk ('settings.json.' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.bak')
        [IO.File]::WriteAllText($res.backup, $cur.Text, (New-Object System.Text.UTF8Encoding([bool]$cur.Bom)))
        # 寫之前再讀一次：期間若被別人改過就放棄（不蓋掉別人的修改）
        $again = Read-TextShared $Path 8
        if ($null -eq $again -or $again.Text -cne $cur.Text) { $res.reason = '檔案在處理期間被改動，已放棄（請重試）'; return $res }
        Write-TextAtomic -Path $Path -Text $r.text -Bom:$cur.Bom -NoDeleteFallback
        $back = Read-TextShared $Path 8
        if ($null -eq $back -or $back.Text -cne $r.text) {
            # 寫入後內容不符：用備份還原
            [IO.File]::Copy($res.backup, $Path, $true)
            $res.reason = '寫入後驗證失敗，已用備份還原'
            return $res
        }
        $res.ok = $true; $res.changed = $true
        return $res
    }
    catch {
        $res.reason = $_.Exception.Message
        return $res
    }
}

# 'true' | 'false' | 'absent' | 'other' | 'invalid' | 'nofile'
function Get-ClaudeSettingBool {
    param([string]$Key, [string]$Path = '')
    if (-not $Path) { $Path = Get-ClaudeSettingsPath }
    try {
        $cur = Read-TextShared $Path 8
        if ($null -eq $cur) { return 'nofile' }
        return (Get-JsonTopLevelBool -Json $cur.Text -Key $Key)
    }
    catch { return 'invalid' }
}

# 檔案是不是完整的 JSON（唯讀）。回傳 @{ state = 'ok' | 'invalid' | 'absent' | 'unknown'; detail; truncated; root; keys; bytes }
#   truncated：檔案被截斷或是空的（真正的損毀）；invalid 但 truncated=false 通常是語法問題（尾端逗號、註解…）
# 優先用 hiddenrun.exe jsoncheck（串流檢查，大檔也不吃記憶體）；沒有 helper 時小檔用 ConvertFrom-Json
function Test-JsonFileValid {
    param([string]$Path, [int]$MaxMB = 64)
    $r = @{ state = 'unknown'; detail = ''; truncated = $false; root = ''; keys = -1; bytes = 0 }
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { $r.state = 'absent'; return $r }
    $len = (Get-Item -LiteralPath $Path -Force).Length
    $r.bytes = $len
    if ($len -eq 0) { $r.state = 'invalid'; $r.truncated = $true; $r.detail = '檔案是空的（0 位元組）'; return $r }
    if ($Script:P -and $Script:P.Helper -and (Test-Path -LiteralPath $Script:P.Helper)) {
        $out = Join-Path $Script:P.Cache ('jsoncheck-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.txt')
        $code = Invoke-Helper -Arguments @('jsoncheck', $Path, '--out', $out, '--max-mb', [string]$MaxMB) -TimeoutSec 60
        $msg = ''
        try { if (Test-Path -LiteralPath $out) { $msg = ([IO.File]::ReadAllText($out)).Trim() } } catch { }
        Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
        if ($code -eq 0) {
            $r.state = 'ok'
            $m = [regex]::Match($msg, 'root=(\w+) keys=(\d+)')
            if ($m.Success) { $r.root = $m.Groups[1].Value; $r.keys = [int]$m.Groups[2].Value }
            return $r
        }
        if ($code -eq 1) { $r.state = 'invalid'; $r.detail = $msg; $r.truncated = ($msg -match '^unexpected end'); return $r }
        $r.detail = "helper 結束碼 $code $msg"
    }
    try {
        $t = Read-TextShared $Path $MaxMB
        if ($len -le 1MB) {
            $j = ConvertFrom-Json -InputObject $t.Text -ErrorAction Stop
            $r.state = 'ok'
            if ($j -is [System.Management.Automation.PSCustomObject]) { $r.root = 'object'; $r.keys = @($j.PSObject.Properties).Count }
            return $r
        }
        $s = $t.Text.Trim()
        if ($s.StartsWith('{') -and $s.EndsWith('}')) { $r.state = 'ok'; $r.detail = '（大檔，只檢查頭尾）' }
        else { $r.state = 'invalid'; $r.detail = '開頭或結尾不是 { }'; $r.truncated = $true }
    }
    catch {
        $r.state = 'invalid'
        $r.detail = $_.Exception.Message
        # 解析失敗時，以「結尾不是 }」推測被截斷（helper 路徑會精確判斷）
        try {
            $tt = ([string](Read-TextShared $Path $MaxMB).Text).Trim()
            if ($tt.Length -gt 0 -and $tt[0] -eq '{' -and $tt[$tt.Length - 1] -ne '}') { $r.truncated = $true }
        }
        catch { }
    }
    return $r
}

function Copy-FileShared {
    param([string]$Src, [string]$Dst)
    $in = [IO.File]::Open($Src, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $out = [IO.File]::Open($Dst, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $in.CopyTo($out) } finally { $out.Dispose() }
    }
    finally { $in.Dispose() }
}

# 確認完整的設定檔留一份「最近一次完好」的備份（放在 ClaudeGuard 自己的資料夾；至少隔 12 小時才更新，保留上一份）
function Save-ConfigLastGood {
    param([string]$Path, [string]$Name)
    try {
        $keep = $true
        if ($Script:Cfg -and $Script:Cfg.Check -is [System.Collections.IDictionary] -and $Script:Cfg.Check.Contains('KeepLastGood')) { $keep = [bool]$Script:Cfg.Check.KeepLastGood }
        if (-not $keep) { return '' }
        $src = Get-Item -LiteralPath $Path -Force
        if ($src.Length -gt 20MB) { return '' }
        $bk = Get-ConfigBackupDir
        Protect-BackupDir $bk
        $dst = Join-Path $bk ($Name + '.lastgood')
        if (Test-Path -LiteralPath $dst) {
            if (((Get-Date).ToUniversalTime() - (Get-Item -LiteralPath $dst).LastWriteTimeUtc).TotalHours -lt 12) { return $dst }
            Move-Item -LiteralPath $dst -Destination ($dst + '.1') -Force
        }
        Copy-FileShared -Src $Path -Dst $dst
        return $dst
    }
    catch { return '' }
}

#endregion

#region ── 設定、路徑、狀態 ─────────────────────────────────────────────────

function Get-DefaultConfig {
    return @{
        SyncDir   = ''
        DryRun    = $false
        LoopMaxMin = 110
        Remote    = @{ Token = '' }
        Desktop   = @{
            Enabled               = $true
            ExePath               = ''
            LaunchCommand         = ''
            MainLog               = ''
            UpdateSuspectRegex    = 'beforeQuitForUpdate|going down for update|quitAndInstall|update-downloaded|Relaunch to apply|Restart to update'
            UpdaterProcessRegex   = '(?i)\\AnthropicClaude\\Update\.exe|Squirrel|ClaudeSetup'
            CleanQuitRegex        = ''
            InferManualQuit       = $false
            UpdateGraceMin        = 20
            UpdateMaxWaitMin      = 45
            StartupGraceSec       = 90
            StableSec             = 30
            HungSec               = 120
            LatestCheckEveryMin   = 180
            LatestUrl             = ''
            OutdatedGraceHours    = 12
            InstallerArgs         = @()
            InstallerTimeoutMin   = 15
            UseWinget             = $false
            WingetId              = 'Anthropic.Claude'
            Services              = @('CoworkVMService')
            UseRestartManager     = $true
            IdleSec               = 60
            IdleCpuPct            = 5
            IdleSampleSec         = 8
            MaxIdleWaitMin        = 10
            DestructiveCooldownMin = 3
            ReinstallCooldownMin  = 30
            InstallCheckEveryMin  = 360
            VersionParts          = 3
        }
        DeepRepair = @{
            Armed             = $true
            CooldownMin       = 60
            BackupRoot        = ''
            BackupKeep        = 3
            MinFreeGB         = 5
            SkipDirOverMB     = 500
            CacheDirs         = @('Cache', 'Code Cache', 'GPUCache', 'DawnCache', 'DawnGraphiteCache', 'DawnWebGPUCache', 'GrShaderCache', 'ShaderCache')
            ResetAppData      = $false
            KeepFiles         = @('claude_desktop_config.json')
        }
        Install   = @{ BypassAddedByGuard = $false; PrevAcSleepSec = -1 }
        Check     = @{ KeepLastGood = $true }     # 檢查時替 Claude 的三個設定檔各留一份「最近完好」複本（只放在 ClaudeGuard 自己的資料夾）；false = 不留
        Rc        = @{
            Enabled               = $true
            CliPath               = ''
            ProjectsRoot          = ''
            DefaultPermissionMode = 'default'     # 免核准（bypassPermissions）要本人同意：由安裝程式或 Check -Fix 明確寫入
            BypassAccepted        = $false
            Servers               = @(@{ Name = 'main'; Dir = ''; Title = ''; PermissionMode = ''; Spawn = ''; Capacity = 0; ExtraArgs = @(); Enabled = $true })
            ExtraArgs             = @('--verbose')
            LaunchMode            = 'auto'
            QuickExitSec          = 60
            QuickExitsToSwitch    = 3
            UnsetEnv              = @('ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_BASE_URL', 'CLAUDE_CODE_OAUTH_TOKEN',
                'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX', 'CLAUDE_CODE_USE_FOUNDRY',
                'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC', 'DISABLE_GROWTHBOOK')
            MaxLogMB              = 5
            MaxDebugMB            = 50
            Backoff               = @(5, 15, 60, 300)
            StartupWaitSec        = 120
            StaleMin              = 30
            NoConnGraceSec        = 90
            MaxRestartsPerHour    = 6
            SoftMaxWaitMin        = 30
            AuthCheckEveryMin     = 60
            CliCheckEveryMin      = 360
            OkRegex               = ''
            DeadRegex             = 'Reconnect exhausted|Permanent close code|not reconnecting|could not reach the Remote Control server for about'
            E2E                   = @{ Enabled = $true; EveryMin = 360; WaitSec = 240; SessionId = ''; RetryUnsupportedHours = 24 }
            MaxProjects           = 5
            NewProjGitInit        = $true
            IdleSec               = 120
        }
    }
}

function Initialize-Guard {
    $homeDir = $GuardHome
    if (-not $homeDir) { $homeDir = Join-Path $env:LOCALAPPDATA 'ClaudeGuard' }
    $Script:P = @{
        Home     = $homeDir
        Config   = Join-Path $homeDir 'guard.json'
        StateDir = Join-Path $homeDir 'state'
        State    = Join-Path $homeDir 'state\state.json'
        Projects = Join-Path $homeDir 'state\projects.json'
        Logs     = Join-Path $homeDir 'logs'
        RcDir    = Join-Path $homeDir 'rc'
        Elevated = Join-Path $homeDir 'elevated'
        Cache    = Join-Path $homeDir 'cache'
        Helper   = Join-Path $homeDir 'hiddenrun.exe'
        Script   = $PSCommandPath
        SyncHost = ''
        Inbox    = Join-Path $homeDir 'inbox'
        Done     = Join-Path $homeDir 'done'
    }
    foreach ($d in @($Script:P.StateDir, $Script:P.Logs, $Script:P.RcDir, $Script:P.Cache)) {
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
    $Script:LogFile = Join-Path $Script:P.Logs 'guard.log'
    Import-GuardConfig
    if ($Script:Cfg.SyncDir) {
        $Script:P.SyncHost = Join-Path ([string]$Script:Cfg.SyncDir) $env:COMPUTERNAME
        $Script:P.Inbox = Join-Path $Script:P.SyncHost 'inbox'
        $Script:P.Done = Join-Path $Script:P.SyncHost 'done'
    }
    foreach ($d in @($Script:P.Inbox, $Script:P.Done)) {
        try { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
        catch { Write-GuardLog -Level WARN -Msg "無法建立 $d：$($_.Exception.Message)" }
    }
    $Script:DryRunEffective = $DryRun.IsPresent -or [bool]$Script:Cfg.DryRun
}

function Import-GuardConfig {
    $cfg = Get-DefaultConfig
    $Script:ConfigProblems = @()
    try {
        $user = Read-JsonFile $Script:P.Config
        if ($user) { Merge-Into -Base $cfg -Over $user }
    }
    catch {
        $Script:ConfigProblems += "guard.json 解析失敗，暫用預設值：$($_.Exception.Message)"
    }
    if (-not $cfg.Rc.ProjectsRoot) { $cfg.Rc.ProjectsRoot = Join-Path $env:USERPROFILE 'ClaudeProjects' }
    $Script:Cfg = $cfg
}

function Get-NewState {
    return @{ v = 1; guard = @{ paused = $false }; desktop = @{ phase = 'normal'; step = 0 }; rc = @{}; logs = @{}; cli = @{}; events = @(); lastCommand = @{} }
}

function Import-State {
    $s = $null
    try { $s = Read-JsonFile $Script:P.State }
    catch { Write-GuardLog -Level WARN -Msg "state.json 損毀，重建：$($_.Exception.Message)" }
    if (-not ($s -is [hashtable])) { $s = Get-NewState }
    foreach ($k in @('guard', 'desktop', 'rc', 'logs', 'cli', 'lastCommand')) { [void](Get-SubDict $s $k) }
    if (-not $s.Contains('events')) { $s.events = @() }
    $Script:State = $s
}

function Save-State {
    try { Write-JsonFile -Path $Script:P.State -Obj $Script:State }
    catch { Write-GuardLog -Level ERROR -Msg "寫入 state 失敗：$($_.Exception.Message)" }
}

#endregion

#region ── 程序、連線、閒置 ─────────────────────────────────────────────────

function Get-ProcSnapshot {
    $snap = @{}
    try {
        $list = Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId, Name, ExecutablePath, CommandLine, CreationDate -ErrorAction Stop
        foreach ($p in $list) {
            $snap[[int]$p.ProcessId] = [pscustomobject]@{
                Pid = [int]$p.ProcessId; Ppid = [int]$p.ParentProcessId; Name = [string]$p.Name
                Path = [string]$p.ExecutablePath; Cmd = [string]$p.CommandLine; Created = $p.CreationDate
            }
        }
    }
    catch { Write-GuardLog -Level WARN -Msg "讀取程序清單失敗：$($_.Exception.Message)" }
    return $snap
}

function Get-Descendants {
    param([hashtable]$Snap, [int]$RootPid)
    $result = New-Object System.Collections.Generic.List[int]
    if (-not $Snap.ContainsKey($RootPid)) { return , $result.ToArray() }
    $children = @{}
    foreach ($p in $Snap.Values) {
        if (-not $children.ContainsKey($p.Ppid)) { $children[$p.Ppid] = New-Object System.Collections.Generic.List[int] }
        $children[$p.Ppid].Add($p.Pid)
    }
    $result.Add($RootPid)
    $queue = New-Object System.Collections.Generic.Queue[int]
    $queue.Enqueue($RootPid)
    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        if (-not $children.ContainsKey($cur)) { continue }
        foreach ($c in $children[$cur]) {
            if ($c -eq $cur -or $result.Contains($c)) { continue }
            # PID 重用時避免假親子關係：子程序不得早於父程序建立
            $pc = $Snap[$cur].Created
            $cc = $Snap[$c].Created
            if ($pc -and $cc -and $cc -lt $pc) { continue }
            $result.Add($c)
            $queue.Enqueue($c)
        }
    }
    return , $result.ToArray()
}

function Test-LoopbackAddr {
    param([string]$Addr)
    $a = $Addr.Trim('[', ']')
    return ($a -match '^(127\.|::1$|::ffff:127\.|0\.0\.0\.0$|::$)')
}

# 有「已建立」對外 TCP 連線（任何連接埠、排除本機迴路）的程序。
# 不限 443：走公司 Proxy 時連線目標是 Proxy 的連接埠
function Get-NetConnPids {
    if ($null -ne $Script:ConnCache) { return $Script:ConnCache }
    $set = @{}
    $done = $false
    if (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) {
        try {
            foreach ($c in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)) {
                if (-not (Test-LoopbackAddr ([string]$c.RemoteAddress))) { $set[[int]$c.OwningProcess] = $true }
            }
            $done = $true
        }
        catch { }
    }
    if (-not $done) {
        try {
            foreach ($line in @(& netstat.exe -ano -p TCP 2>$null) + @(& netstat.exe -ano -p TCPv6 2>$null)) {
                $f = -split [string]$line
                if ($f.Count -lt 5 -or $f[0] -notmatch '^TCP' -or $f[3] -notmatch $Script:EstablishedRegex) { continue }
                $i = $f[2].LastIndexOf(':')
                if ($i -le 0) { continue }
                if (-not (Test-LoopbackAddr $f[2].Substring(0, $i))) { $set[[int]$f[4]] = $true }
            }
        }
        catch { }
    }
    $Script:ConnCache = $set
    return $set
}

function Get-CpuSeconds {
    param([int[]]$Pids)
    $sum = 0.0
    foreach ($id in @($Pids)) {
        $p = Get-Process -Id $id -ErrorAction SilentlyContinue
        if ($p) { try { $sum += $p.TotalProcessorTime.TotalSeconds } catch { } }
    }
    return $sum
}

function ConvertTo-ProjectKey {
    param([string]$Dir)
    return [regex]::Replace($Dir.TrimEnd('\'), '[^A-Za-z0-9]', '-')
}

function Get-ClaudeProjectsRoot {
    return (Join-Path $env:USERPROFILE '.claude\projects')
}

# 某個工作資料夾的對話紀錄資料夾：本身，加上它底下的 worktree / 子資料夾（名稱以「本身-」開頭）
function Get-ProjectTranscriptDirs {
    param([string]$ProjectDir)
    $root = Get-ClaudeProjectsRoot
    $res = New-Object System.Collections.Generic.List[string]
    if (-not $ProjectDir -or -not (Test-Path -LiteralPath $root)) { return }
    $key = ConvertTo-ProjectKey $ProjectDir
    try {
        foreach ($d in [IO.Directory]::EnumerateDirectories($root)) {
            $n = [IO.Path]::GetFileName($d)
            if ($n.Equals($key, [StringComparison]::OrdinalIgnoreCase) -or $n.StartsWith($key + '-', [StringComparison]::OrdinalIgnoreCase)) { $res.Add($d) }
        }
    }
    catch { }
    # 逐一輸出（呼叫端用 @() 收集）
    return $res.ToArray()
}

function Get-NewestJsonlAgeSec {
    param([string]$ProjectDir = '')
    $dirs = @()
    if ($ProjectDir) { $dirs = @(Get-ProjectTranscriptDirs $ProjectDir) }
    else {
        $root = Get-ClaudeProjectsRoot
        if (Test-Path -LiteralPath $root) { $dirs = @($root) }
    }
    $newest = [DateTime]::MinValue
    foreach ($dir in $dirs) {
        try {
            foreach ($f in [IO.Directory]::EnumerateFiles($dir, '*.jsonl', [IO.SearchOption]::AllDirectories)) {
                $t = [IO.File]::GetLastWriteTimeUtc($f)
                if ($t -gt $newest) { $newest = $t }
            }
        }
        catch { }
    }
    if ($newest -eq [DateTime]::MinValue) { return 999999 }
    return [int]([DateTime]::UtcNow - $newest).TotalSeconds
}

function Get-FileTailText {
    param([string]$Path, [int]$MaxBytes = 1048576)
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $take = [int][Math]::Min([int64]$fs.Length, [int64]$MaxBytes)
        if ($take -le 0) { return '' }
        [void]$fs.Seek(-$take, [IO.SeekOrigin]::End)
        $buf = New-Object byte[] $take
        $read = 0
        while ($read -lt $take) {
            $n = $fs.Read($buf, $read, $take - $read)
            if ($n -le 0) { break }
            $read += $n
        }
        return [Text.Encoding]::UTF8.GetString($buf, 0, $read)
    }
    finally { $fs.Dispose() }
}

# 測試訊息是否已出現在本機會話的對話紀錄（代表訊息已經由 RC 連線送進這台電腦的會話）
function Test-NonceInTranscripts {
    param([string]$ProjectDir, [string]$Nonce, [int64]$SinceUnix)
    $since = [DateTimeOffset]::FromUnixTimeSeconds([Math]::Max([int64]0, $SinceUnix - 10)).UtcDateTime
    foreach ($d in (Get-ProjectTranscriptDirs $ProjectDir)) {
        try {
            foreach ($f in [IO.Directory]::EnumerateFiles($d, '*.jsonl', [IO.SearchOption]::AllDirectories)) {
                if ([IO.File]::GetLastWriteTimeUtc($f) -lt $since) { continue }
                if ((Get-FileTailText -Path $f).Contains($Nonce)) { return $true }
            }
        }
        catch { }
    }
    return $false
}

function Test-IdleOnce {
    param([int[]]$Pids, [string]$ProjectDir = '', [int]$IdleSec = 60)
    $sample = [Math]::Max(2, [int]$Script:Cfg.Desktop.IdleSampleSec)
    $c0 = Get-CpuSeconds $Pids
    Start-Sleep -Seconds $sample
    $c1 = Get-CpuSeconds $Pids
    $pct = (($c1 - $c0) / $sample) * 100
    $age = Get-NewestJsonlAgeSec $ProjectDir
    return @{ Idle = (($pct -lt [double]$Script:Cfg.Desktop.IdleCpuPct) -and ($age -ge $IdleSec)); Cpu = [Math]::Round($pct, 1); JsonlAge = $age }
}

# 等到閒置或逾時；這些等待只是讓手上工作有時間收尾，逾時一律繼續修復
function Wait-Idle {
    param([int[]]$Pids, [string]$Label, [string]$ProjectDir = '', [int]$IdleSec = 60, [int]$MaxMin = -1)
    if ($MaxMin -lt 0) { $MaxMin = [int]$Script:Cfg.Desktop.MaxIdleWaitMin }
    $until = (Get-UnixNow) + $MaxMin * 60
    while ($true) {
        $t = Test-IdleOnce -Pids $Pids -ProjectDir $ProjectDir -IdleSec $IdleSec
        if ($t.Idle) { return $true }
        if ((Get-UnixNow) -ge $until) {
            Write-GuardLog -Level WARN -Msg "$Label 等待閒置逾時（CPU $($t.Cpu)%、對話 $($t.JsonlAge) 秒前更新），繼續執行"
            return $false
        }
        Write-GuardLog -Level INFO -Msg "$Label 正在工作（CPU $($t.Cpu)%、對話 $($t.JsonlAge) 秒前更新），稍候"
        if (Wait-WithInbox -Seconds 50) { return $false }
    }
}

#endregion

#region ── 檔案增量讀取 ─────────────────────────────────────────────────────

function Get-FileHead {
    param([IO.FileStream]$Fs, [int]$Len)
    if ($Len -le 0) { return '' }
    [void]$Fs.Seek(0, [IO.SeekOrigin]::Begin)
    $b = New-Object byte[] $Len
    $n = $Fs.Read($b, 0, $Len)
    if ($n -le 0) { return '' }
    return [BitConverter]::ToString($b, 0, $n)
}

# 只讀上次之後新增的內容。輪替判斷看「檔案變小」或「開頭 64 位元組變了」，
# 不用建立時間（NTFS 檔名 tunneling 會沿用舊的建立時間）
function Read-FileDelta {
    param([string]$Path, [string]$Key, [int]$FirstTailKB = 64, [int]$MaxReadKB = 1024)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return '' }
    $logs = Get-SubDict $Script:State 'logs'
    $prev = Get-Val $logs $Key
    # 換了檔案（例如 Desktop log 位置改變）：當作第一次讀，只看尾端，避免把舊歷史當成新訊號
    if ($prev -is [System.Collections.IDictionary] -and $prev.Contains('path') -and [string]$prev.path -ne $Path) { $prev = $null }
    $text = ''
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $len = [int64]$fs.Length
        $start = [int64]0
        if ($null -eq $prev) { $start = [Math]::Max([int64]0, $len - [int64]$FirstTailKB * 1024) }
        else {
            $poff = [int64](Get-Val $prev 'off' 0)
            $phl = [int](Get-Val $prev 'headLen' 0)
            $rotated = ($len -lt $poff)
            if (-not $rotated -and $phl -gt 0) {
                if ($len -lt $phl -or (Get-FileHead -Fs $fs -Len $phl) -ne [string](Get-Val $prev 'head' '')) { $rotated = $true }
            }
            if ($rotated) { $start = 0 } else { $start = $poff }
        }
        if ($len - $start -gt [int64]$MaxReadKB * 1024) { $start = $len - [int64]$MaxReadKB * 1024 }
        if ($len -gt $start) {
            [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
            $count = [int]($len - $start)
            $buf = New-Object byte[] $count
            $read = 0
            while ($read -lt $count) {
                $n = $fs.Read($buf, $read, $count - $read)
                if ($n -le 0) { break }
                $read += $n
            }
            $text = [Text.Encoding]::UTF8.GetString($buf, 0, $read)
            $len = $start + $read
        }
        $hl = [int][Math]::Min([int64]64, $len)
        $logs[$Key] = @{ off = $len; head = (Get-FileHead -Fs $fs -Len $hl); headLen = $hl; at = (Get-UnixNow); path = $Path }
    }
    finally { $fs.Dispose() }
    return $text
}

function Get-FileTail {
    param([string]$Path, [int]$Lines = 40)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return '(無)' }
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $len = $fs.Length
            $take = [int][Math]::Min($len, 65536)
            [void]$fs.Seek($len - $take, [IO.SeekOrigin]::Begin)
            $buf = New-Object byte[] $take
            $read = $fs.Read($buf, 0, $take)
            $all = [Text.Encoding]::UTF8.GetString($buf, 0, $read) -split "`r?`n"
            return (($all | Select-Object -Last $Lines) -join "`r`n")
        }
        finally { $fs.Dispose() }
    }
    catch { return "(讀取失敗：$($_.Exception.Message))" }
}

#endregion

#region ── 指令（inbox） ───────────────────────────────────────────────────

function Test-IgnoredInboxEntry {
    param([string]$Name, [IO.FileAttributes]$Attr = [IO.FileAttributes]::Normal)
    if (-not $Name) { return $true }
    if ($Name.StartsWith('.') -or $Name.StartsWith('~')) { return $true }
    $l = $Name.ToLowerInvariant()
    if ($l -in @('desktop.ini', 'thumbs.db', '.ds_store')) { return $true }
    if ($l -match '\.(tmp|partial|crdownload|download)$') { return $true }
    if (($Attr -band ([IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System)) -ne 0) { return $true }
    return $false
}

function ConvertFrom-CommandName {
    param([string]$Name)
    if (-not $Name) { return $null }
    $n = $Name.Trim()
    $n = [regex]::Replace($n, '\.(txt|md|cmd|docx?|json|log|rtf)$', '', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $token = ''
    $at = $n.LastIndexOf('@')
    if ($at -gt 0) { $token = $n.Substring($at + 1).Trim(); $n = $n.Substring(0, $at) }
    $n = $n.Trim().ToLowerInvariant()
    if ($Script:CommandAliases.ContainsKey($n)) { $n = $Script:CommandAliases[$n] }
    $m = [regex]::Match($n, $Script:CmdNameRegex)
    if ($m.Success) { return @{ Cmd = $m.Groups[1].Value; Arg = $m.Groups[2].Value; Token = $token } }
    if ($Script:SimpleCommands -contains $n) { return @{ Cmd = $n; Arg = ''; Token = $token } }
    return $null
}

function Move-ToDone {
    param([IO.FileSystemInfo]$Item)
    try {
        if (-not (Test-Path -LiteralPath $Script:P.Done)) { New-Item -ItemType Directory -Path $Script:P.Done -Force | Out-Null }
        $dest = Join-Path $Script:P.Done ((Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $Item.Name)
        Move-Item -LiteralPath $Item.FullName -Destination $dest -Force -ErrorAction Stop
    }
    catch {
        try { Remove-Item -LiteralPath $Item.FullName -Recurse -Force -ErrorAction Stop }
        catch { Write-GuardLog -Level WARN -Msg "無法移走指令 $($Item.Name)：$($_.Exception.Message)" }
    }
}

function Get-InboxCommands {
    $out = New-Object System.Collections.ArrayList
    $inbox = $Script:P.Inbox
    if (-not $inbox -or -not (Test-Path -LiteralPath $inbox)) { return }
    $items = @(Get-ChildItem -LiteralPath $inbox -Force -ErrorAction SilentlyContinue |
            Where-Object { -not (Test-IgnoredInboxEntry -Name $_.Name -Attr $_.Attributes) } | Sort-Object LastWriteTime)
    $token = [string]$Script:Cfg.Remote.Token
    foreach ($it in $items) {
        $parsed = ConvertFrom-CommandName $it.Name
        $content = ''
        if (-not $it.PSIsContainer -and $it.Length -lt 4096) {
            try { $content = [string](Get-Content -LiteralPath $it.FullName -Raw -ErrorAction Stop) } catch { }
            if ($null -eq $content) { $content = '' }   # 空檔案時 Get-Content 沒有輸出
        }
        Move-ToDone $it
        if (-not $parsed) { Add-GuardEvent "忽略不認得的指令「$($it.Name)」"; continue }
        if ($token -and $parsed.Token -ne $token -and $content.Trim() -ne $token) { Add-GuardEvent "指令「$($it.Name)」token 不符，已忽略"; continue }
        [void]$out.Add($parsed)
    }
    return $out.ToArray()
}

# 睡眠期間每 10 秒看一次 inbox；有指令就立刻處理。回傳 $true 表示已暫停
function Wait-WithInbox {
    param([int]$Seconds)
    $until = (Get-UnixNow) + [Math]::Max(1, $Seconds)
    while ((Get-UnixNow) -lt $until) {
        Start-Sleep -Seconds ([Math]::Min(10, [Math]::Max(1, $until - (Get-UnixNow))))
        $cmds = @(Get-InboxCommands)
        foreach ($c in $cmds) { Invoke-GuardCommand $c }
        if ($cmds.Count -gt 0) { Save-State; Write-Status; return [bool]$Script:State.guard.paused }
    }
    return [bool]$Script:State.guard.paused
}

function Invoke-GuardCommand {
    param([hashtable]$C)
    $name = [string]$C.Cmd
    $arg = [string]$C.Arg
    $label = $name
    if ($arg) { $label = "$name-$arg" }
    Write-GuardLog -Level ACT -Msg "收到指令：$label"
    $result = ''
    $snap = $null
    try {
        switch ($name) {
            'status' { $result = '狀態已更新' }
            'listproj' { $result = '專案清單列在狀態檔' }
            'diag' { $result = '診斷報告：' + (Invoke-Diag) + '（留在本機，不同步）' }
            'probe' { $Script:ForceProbe = $true; $Script:Incident = $true; $result = '已執行完整檢查（含端對端測試）' }
            'pause' { $Script:State.guard.paused = $true; $result = '守護已暫停；RC 伺服器維持現狀，Desktop 不再自動拉起' }
            'resume' { $Script:State.guard.paused = $false; $Script:Incident = $true; $result = '守護已恢復' }
            'desktop-off' {
                $Script:State.desktop.userOff = $true
                $snap = Get-ProcSnapshot
                $f = Get-DesktopFacts $snap
                Stop-Desktop -Facts $f -Why '使用者要求關閉'
                $result = 'Desktop 已關閉，並保持關閉直到 desktop-on'
            }
            'desktop-on' {
                $Script:State.desktop.userOff = $false
                $Script:State.desktop.softOff = $false
                $Script:Incident = $true
                $result = 'Desktop 將立即啟動'
            }
            { $_ -in @('restart', 'restart-desktop', 'force') } {
                $Script:Incident = $true
                if ($Script:Cfg.Desktop.Enabled) {
                    $snap = Get-ProcSnapshot
                    $f = Get-DesktopFacts $snap
                    [void](Invoke-DesktopStep -Facts $f -Step 2 -Why "指令 $name" -SkipIdle:($name -eq 'force') -IgnoreCooldown)
                }
                if ($name -eq 'restart') { foreach ($srv in (Get-RcServers)) { [void](Restart-RcServer -Srv $srv -Why '指令 restart' -IgnoreLimit) } }
                $result = '已重啟，驗證中'
            }
            'restart-rc' {
                $Script:Incident = $true
                $targets = @(Get-RcServers | Where-Object { -not $arg -or $_.Name -eq $arg })
                if ($targets.Count -eq 0) { $result = "找不到 RC 伺服器 $arg" }
                else { foreach ($srv in $targets) { [void](Restart-RcServer -Srv $srv -Why '指令' -IgnoreLimit) }; $result = 'RC 已重啟，驗證中' }
            }
            'update' {
                $Script:Incident = $true
                $snap = Get-ProcSnapshot
                $f = Get-DesktopFacts $snap
                $lt = Get-LatestDesktop -Force
                $Script:State.desktop.expectVersion = [string]$lt.version
                [void](Invoke-DesktopStep -Facts $f -Step 4 -Why '指令 update' -IgnoreCooldown)
                $result = "已執行更新（目標 $($lt.version)），驗證中"
            }
            'cliupdate' { $Script:Incident = $true; $result = Update-Cli -Why '指令 cliupdate' }
            { $_ -in @('deep', 'deep-force') } {
                $Script:Incident = $true
                $snap = Get-ProcSnapshot
                $f = Get-DesktopFacts $snap
                [void](Invoke-DesktopStep -Facts $f -Step 5 -Why "指令 $name" -IgnoreCooldown:($name -eq 'deep-force'))
                $result = '已執行深度修復，驗證中'
            }
            'check' {
                $cr = Invoke-GuardCheck
                $result = "檢查完成：通過 $($cr.Counts.PASS)／注意 $($cr.Counts.WARN)／失敗 $($cr.Counts.FAIL)；報告 check.txt（同步資料夾也有一份）"
            }
            'debug' {
                $zip = Invoke-DebugBundle
                $copied = ''
                if ($Script:P.SyncHost -and (Test-Path -LiteralPath $Script:P.SyncHost)) {
                    try {
                        if ((Get-Item -LiteralPath $zip).Length -le 25MB) {
                            Copy-Item -LiteralPath $zip -Destination (Join-Path $Script:P.SyncHost 'debug-latest.zip') -Force
                            $copied = '；已複製到同步資料夾 debug-latest.zip'
                        }
                        else { $copied = '；檔案過大，未複製到同步資料夾' }
                    }
                    catch { $copied = '；複製到同步資料夾失敗' }
                }
                $result = "除錯包：$zip$copied"
            }
            'debug-on' { $result = Set-DebugMode -On $true }
            'debug-off' { $result = Set-DebugMode -On $false }
            'rc-off' { $result = Stop-RcServer -Name $arg -KeepOff }
            { $_ -in @('rc-on', 'startproj') } { $Script:Incident = $true; $result = Start-RcServer -Name $arg }
            'newproj' { $Script:Incident = $true; $result = New-RcProject -Name $arg }
            'stopproj' { $result = Remove-RcProject -Name $arg }
            default { $result = '不支援' }
        }
    }
    catch {
        $result = "失敗：$($_.Exception.Message)"
        Write-GuardLog -Level ERROR -Msg "指令 $label 失敗：$($_.Exception.Message)`n$($_.ScriptStackTrace)"
    }
    $Script:State.lastCommand = @{ cmd = $label; at = (Get-UnixNow); result = $result }
    Add-GuardEvent "指令 $label → $result"
}

#endregion

#region ── Desktop ────────────────────────────────────────────────────────

function Get-DesktopInstall {
    param([switch]$Refresh)
    $d = $Script:State.desktop
    $cached = Get-Val $d 'install'
    $now = Get-UnixNow
    $every = [int]$Script:Cfg.Desktop.InstallCheckEveryMin * 60
    if (-not $Refresh -and $cached -is [hashtable] -and ($now - [int64](Get-Val $cached 'checkedAt' 0)) -lt $every) { return $cached }
    $inst = @{ Type = 'None'; Version = ''; Root = ''; Exe = ''; Launcher = ''; Aumid = ''; PackageName = ''; PackageFamilyName = ''; PackageFullName = ''; Status = ''; checkedAt = $now }
    try {
        $pkgs = @()
        $known = [string](Get-Val $cached 'PackageName' '')
        if ($known) { $pkgs = @(Get-AppxPackage -Name $known -ErrorAction SilentlyContinue) }
        if ($pkgs.Count -eq 0) { $pkgs = @(Get-AppxPackage -Name '*Claude*' -ErrorAction SilentlyContinue | Where-Object { [string]$_.Publisher -match 'Anthropic' }) }
        $pkg = $pkgs | Sort-Object { ConvertTo-NormVersion ([string]$_.Version) } -Descending | Select-Object -First 1
        if ($pkg) {
            $inst.Type = 'MSIX'
            $inst.Version = [string]$pkg.Version
            $inst.Root = [string]$pkg.InstallLocation
            $inst.PackageName = [string]$pkg.Name
            $inst.PackageFamilyName = [string]$pkg.PackageFamilyName
            $inst.PackageFullName = [string]$pkg.PackageFullName
            $inst.Status = [string]$pkg.Status
            try {
                $man = Get-AppxPackageManifest -Package $pkg.PackageFullName -ErrorAction Stop
                $app = @($man.Package.Applications.Application)[0]
                if ($app) {
                    $inst.Aumid = '{0}!{1}' -f $pkg.PackageFamilyName, $app.Id
                    if ($app.Executable) { $inst.Exe = Join-Path $inst.Root ([string]$app.Executable) }
                }
            }
            catch { Write-GuardLog -Level WARN -Msg "讀取 Desktop 套件資訊失敗：$($_.Exception.Message)" }
        }
    }
    catch { Write-GuardLog -Level WARN -Msg "查詢 MSIX 套件失敗：$($_.Exception.Message)" }
    if ($inst.Type -eq 'None') {
        $sq = Join-Path $env:LOCALAPPDATA 'AnthropicClaude'
        if (Test-Path -LiteralPath $sq) {
            $apps = @(Get-ChildItem -LiteralPath $sq -Directory -Filter 'app-*' -ErrorAction SilentlyContinue | ForEach-Object {
                    $v = ConvertTo-NormVersion ($_.Name.Substring(4))
                    if ($v) { [pscustomobject]@{ Dir = $_.FullName; V = $v; S = $_.Name.Substring(4) } }
                } | Sort-Object V -Descending)
            if ($apps.Count -gt 0) {
                $inst.Type = 'Squirrel'
                $inst.Version = $apps[0].S
                $inst.Root = $sq
                $inst.Exe = Join-Path $apps[0].Dir 'claude.exe'
                $stub = Join-Path $sq 'claude.exe'
                if (Test-Path -LiteralPath $stub) { $inst.Launcher = $stub } else { $inst.Launcher = $inst.Exe }
            }
        }
    }
    $override = [string]$Script:Cfg.Desktop.ExePath
    if ($override -and (Test-Path -LiteralPath $override)) {
        if ($inst.Type -eq 'None') { $inst.Type = 'Custom'; $inst.Version = Get-ExeVersion $override }
        $inst.Exe = $override
        $inst.Launcher = $override
        $inst.Root = Split-Path -Parent $override
    }
    $d.install = $inst
    return $inst
}

function Get-ExeVersion {
    param([string]$Path)
    if (-not $Path) { return '' }
    $m = [regex]::Match($Path, '_(\d+\.\d+\.\d+(?:\.\d+)?)_')
    if ($m.Success) { return $m.Groups[1].Value }
    $m = [regex]::Match($Path, 'app-(\d+\.\d+\.\d+(?:\.\d+)?)')
    if ($m.Success) { return $m.Groups[1].Value }
    try {
        $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
        $m = [regex]::Match([string]$vi.ProductVersion, '\d+(\.\d+){1,3}')
        if ($m.Success) { return $m.Value }
    }
    catch { }
    return ''
}

function Find-DesktopProcs {
    param([hashtable]$Snap, [hashtable]$Inst)
    $root = [string]$Inst.Root
    # 沒有安裝路徑就認不出 Desktop：寧可什麼都不動，也不能把 CLI（同樣叫 claude.exe）當成 Desktop 結束掉
    if (-not $root) { return @{ Main = $null; All = @() } }
    $rootSep = $root.TrimEnd('\') + '\'
    $cands = New-Object System.Collections.ArrayList
    foreach ($p in $Snap.Values) {
        if ($p.Name -ne 'claude.exe') { continue }
        $path = [string]$p.Path
        if (-not $path -or -not $path.StartsWith($rootSep, [StringComparison]::OrdinalIgnoreCase)) { continue }
        [void]$cands.Add($p)
    }
    $byPid = @{}
    foreach ($c in $cands) { $byPid[$c.Pid] = $true }
    $main = @($cands | Where-Object { $_.Cmd -notmatch '--type=' -and -not $byPid.ContainsKey($_.Ppid) } | Sort-Object Created) | Select-Object -First 1
    return @{ Main = $main; All = $cands.ToArray() }
}

function Get-DesktopFacts {
    param([hashtable]$Snap, [switch]$RefreshInstall)
    $inst = Get-DesktopInstall -Refresh:$RefreshInstall
    $found = Find-DesktopProcs -Snap $Snap -Inst $inst
    # 快取的安裝資訊可能過期（MSIX 更新後安裝路徑會換）：找不到程序或版本對不上時重新查詢
    $stale = (-not $found.Main) -or ((Compare-Ver (Get-ExeVersion $found.Main.Path) ([string]$inst.Version) 3) -gt 0)
    if (-not $RefreshInstall -and $stale) {
        $inst = Get-DesktopInstall -Refresh
        $found = Find-DesktopProcs -Snap $Snap -Inst $inst
    }
    $f = @{ Inst = $inst; Main = $found.Main; Pids = @(); PidCreated = @{}; Running = $false; Responding = $null; RunningVersion = ''; AgeSec = 0; Updater = $false }
    if ($found.Main) {
        $f.Running = $true
        $f.Pids = Get-Descendants -Snap $Snap -RootPid $found.Main.Pid
        # 記下每個程序的建立時間：之後結束程序前用來確認 PID 沒有被別的程式重用
        foreach ($id in @($f.Pids)) {
            if ($Snap.ContainsKey([int]$id) -and $Snap[[int]$id].Created) { $f.PidCreated[[int]$id] = $Snap[[int]$id].Created }
        }
        $f.RunningVersion = Get-ExeVersion $found.Main.Path
        if ($found.Main.Created) { $f.AgeSec = [int]((Get-Date) - $found.Main.Created).TotalSeconds }
        try { $f.Responding = [bool](Get-Process -Id $found.Main.Pid -ErrorAction Stop).Responding } catch { $f.Responding = $null }
    }
    $ux = [string]$Script:Cfg.Desktop.UpdaterProcessRegex
    if ($ux) {
        foreach ($p in $Snap.Values) {
            if (("{0} {1}" -f $p.Path, $p.Cmd) -match $ux) { $f.Updater = $true; break }
        }
    }
    return $f
}

function Get-DesktopDataDirs {
    param([hashtable]$Inst)
    $dirs = @()
    $a = Join-Path $env:APPDATA 'Claude'
    if (Test-Path -LiteralPath $a) { $dirs += $a }
    if ($Inst -and $Inst.PackageFamilyName) {
        $b = Join-Path $env:LOCALAPPDATA ('Packages\{0}\LocalCache\Roaming\Claude' -f $Inst.PackageFamilyName)
        if (Test-Path -LiteralPath $b) { $dirs += $b }
    }
    return , $dirs
}

function Get-DesktopLogPath {
    param([hashtable]$Inst)
    if ($Script:Cfg.Desktop.MainLog) { return [string]$Script:Cfg.Desktop.MainLog }
    $best = ''
    $bestT = [DateTime]::MinValue
    foreach ($d in (Get-DesktopDataDirs $Inst)) {
        $p = Join-Path $d 'logs\main.log'
        if (Test-Path -LiteralPath $p) {
            $t = (Get-Item -LiteralPath $p).LastWriteTimeUtc
            if ($t -gt $bestT) { $best = $p; $bestT = $t }
        }
    }
    return $best
}

function Get-DesktopLogSignals {
    param([string]$Text)
    $r = @{ Suspect = $false; SuspectLines = @(); Versions = @(); CleanQuit = $false }
    if (-not $Text) { return $r }
    $sx = [string]$Script:Cfg.Desktop.UpdateSuspectRegex
    $cq = [string]$Script:Cfg.Desktop.CleanQuitRegex
    foreach ($line in ($Text -split "`r?`n")) {
        if (-not $line) { continue }
        if ($sx -and $line -match $sx) {
            $r.Suspect = $true
            $r.SuspectLines += $line.Trim()
            foreach ($m in [regex]::Matches($line, $Script:DesktopVersionRegex)) { $r.Versions += $m.Groups[1].Value }
        }
        if ($cq -and $line -match $cq) { $r.CleanQuit = $true }
    }
    return $r
}

function Get-RedirectLocation {
    param([string]$Url)
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    $resp = $null
    try {
        $req = [Net.HttpWebRequest]::Create($Url)
        $req.Method = 'GET'
        $req.AllowAutoRedirect = $false
        $req.Timeout = 20000
        $req.ReadWriteTimeout = 20000
        $req.UserAgent = "ClaudeGuard/$Script:GuardVersion"
        $resp = $req.GetResponse()
        return [string]$resp.Headers['Location']
    }
    catch [Net.WebException] {
        if ($_.Exception.Response) { return [string]$_.Exception.Response.Headers['Location'] }
        Write-GuardLog -Level WARN -Msg "網路請求失敗 $Url：$($_.Exception.Message)"
        return ''
    }
    catch {
        Write-GuardLog -Level WARN -Msg "網路請求失敗 $Url：$($_.Exception.Message)"
        return ''
    }
    finally { if ($resp) { $resp.Close() } }
}

function ConvertFrom-ReleaseUrl {
    param([string]$Url)
    if (-not $Url) { return '' }
    $m = [regex]::Match($Url, '/releases/win32/[^/]+/(\d+\.\d+\.\d+(?:\.\d+)?)/')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function Get-LatestDesktop {
    param([switch]$Force)
    $d = $Script:State.desktop
    $c = Get-Val $d 'latest'
    $now = Get-UnixNow
    if (-not $Force -and $c -is [hashtable] -and ($now - [int64](Get-Val $c 'checkedAt' 0)) -lt [int]$Script:Cfg.Desktop.LatestCheckEveryMin * 60) { return $c }
    $url = [string]$Script:Cfg.Desktop.LatestUrl
    if (-not $url) {
        $arch = 'x64'
        if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') { $arch = 'arm64' }
        $url = "https://claude.ai/api/desktop/win32/$arch/setup/latest/redirect"
    }
    $loc = Get-RedirectLocation $url
    $ver = ConvertFrom-ReleaseUrl $loc
    $res = @{ checkedAt = $now; url = $loc; version = $ver; ok = [bool]$ver }
    if (-not $ver) {
        if ($c -is [hashtable]) { $res.version = [string](Get-Val $c 'version' ''); $res.url = [string](Get-Val $c 'url' '') }
        Write-GuardLog -Level WARN -Msg "查不到 Desktop 最新版（$url → $loc）"
    }
    $d.latest = $res
    return $res
}

function Test-AnthropicSignature {
    param([string]$File)
    try {
        $sig = Get-AuthenticodeSignature -LiteralPath $File
        if ([string]$sig.Status -ne 'Valid') { return $false }
        return ([string]$sig.SignerCertificate.Subject -match 'Anthropic')
    }
    catch { return $false }
}

function Start-Desktop {
    param([hashtable]$Inst, [string]$Why = '')
    if (Test-DryRun "啟動 Desktop（$Why）") { return $true }
    $explorer = Join-Path $env:WINDIR 'explorer.exe'
    $target = [string]$Script:Cfg.Desktop.LaunchCommand
    if (-not $target) {
        if ($Inst.Aumid) { $target = 'shell:AppsFolder\' + $Inst.Aumid }
        elseif ($Inst.Launcher) { $target = $Inst.Launcher }
        else { $target = 'claude://' }
    }
    Write-GuardLog -Level ACT -Msg "啟動 Desktop：$target（$Why）"
    try {
        # 透過 explorer 啟動：Desktop 不會成為本程式的子程序，也以一般權限執行
        Start-Process -FilePath $explorer -ArgumentList (ConvertTo-QuotedArg $target) | Out-Null
        return $true
    }
    catch {
        Write-GuardLog -Level ERROR -Msg "啟動 Desktop 失敗：$($_.Exception.Message)"
        return $false
    }
}

function Stop-Desktop {
    param([hashtable]$Facts, [switch]$SkipIdle, [switch]$Hard, [string]$Why = '')
    if ($Facts.Running) {
        $main = [int]$Facts.Main.Pid
        $mainCreated = $Facts.Main.Created
        # 每一步之前都確認那個 PID 還是當初的 Desktop 主程序（等閒置可能花了好幾分鐘，PID 可能已被別的程式重用）
        $stillMain = { Test-ProcIdentity -ProcId $main -Created $mainCreated }
        if (-not $SkipIdle) { [void](Wait-Idle -Pids $Facts.Pids -Label 'Desktop' -IdleSec ([int]$Script:Cfg.Desktop.IdleSec)) }
        if (Test-DryRun "關閉 Desktop pid=$main（$Why）") { return }
        Write-GuardLog -Level ACT -Msg "關閉 Desktop pid=$main（$Why）"
        # 1. Restart Manager：與安裝程式更新時送出的「請關閉以便更新」相同，讓程式自己收尾
        if ($Script:Cfg.Desktop.UseRestartManager -and (& $stillMain)) {
            [void](Invoke-Helper -Arguments @('rmclose', [string]$main) -TimeoutSec 90)
            [void](Wait-PidsExit -Pids @($main) -Seconds 30)
        }
        # 2. 一般關窗
        if (& $stillMain) {
            try { [void](Get-Process -Id $main -ErrorAction Stop).CloseMainWindow() } catch { }
            [void](Wait-PidsExit -Pids @($main) -Seconds 20)
        }
        # 3. 模擬關機訊息（直接送給視窗）
        if (& $stillMain) {
            [void](Invoke-Helper -Arguments @('close', [string]$main, '--endsession') -TimeoutSec 30)
            [void](Wait-PidsExit -Pids @($main) -Seconds 20)
        }
        # 4. taskkill（不加 /F）
        if (& $stillMain) {
            Stop-PidTree -ProcId $main
            [void](Wait-PidsExit -Pids @($main) -Seconds 20)
        }
        # 5. 最後手段
        if (& $stillMain) {
            Write-GuardLog -Level WARN -Msg "Desktop 未回應關閉要求，強制結束 pid=$main"
            Stop-PidTree -ProcId $main -Force
        }
        [void](Wait-PidsExit -Pids $Facts.Pids -Seconds 15)
    }
    if ($Hard) {
        if (Test-DryRun '清除 Desktop 殘留程序與服務') { return }
        # 只結束「確定是 Desktop 的」程序：①原本程序樹中建立時間吻合者 ②安裝目錄下的 claude.exe ③它們的子孫
        $snap = Get-ProcSnapshot
        $kill = New-Object System.Collections.Generic.HashSet[int]
        foreach ($id in @($Facts.Pids)) {
            $now = $snap[[int]$id]
            $was = $null
            if ($Facts.PidCreated -is [System.Collections.IDictionary]) { $was = $Facts.PidCreated[[int]$id] }
            if ($now -and $now.Created -and $was -and ([Math]::Abs(([DateTime]$now.Created - [DateTime]$was).TotalSeconds) -le 5)) { [void]$kill.Add([int]$id) }
        }
        foreach ($p in @((Find-DesktopProcs -Snap $snap -Inst $Facts.Inst).All)) { [void]$kill.Add([int]$p.Pid) }
        foreach ($id in @($kill)) {
            $subtree = Get-Descendants -Snap $snap -RootPid $id   # 回傳的是包了一層的 int[]：指派給變數才會還原，不能用 @(...)
            foreach ($d in $subtree) { [void]$kill.Add([int]$d) }
        }
        foreach ($id in $kill) { Stop-PidTree -ProcId $id -Force }
        Stop-DesktopServices
    }
}

function Stop-DesktopServices {
    foreach ($name in @($Script:Cfg.Desktop.Services)) {
        if (-not $name) { continue }
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $svc -or [string]$svc.Status -eq 'Stopped') { continue }
        if (Test-DryRun "停止服務 $name") { continue }
        try {
            Stop-Service -Name $name -Force -ErrorAction Stop
            Write-GuardLog -Level ACT -Msg "已停止服務 $name"
            continue
        }
        catch { }
        $r = Invoke-Elevated -Action 'StopService' -Name $name
        if ($r.ok) { Write-GuardLog -Level ACT -Msg "已透過提權工作停止服務 $name" }
        else { Write-GuardLog -Level WARN -Msg "無法停止服務 $name：$($r.message)" }
    }
}

function Invoke-Elevated {
    param([string]$Action, [string]$Name, [int]$TimeoutSec = 90)
    $dir = $Script:P.Elevated
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $id = [guid]::NewGuid().ToString('N')
    $respPath = Join-Path $dir 'response.json'
    Remove-Item -LiteralPath $respPath -Force -ErrorAction SilentlyContinue
    Write-JsonFile -Path (Join-Path $dir 'request.json') -Obj @{ id = $id; action = $Action; name = $Name; at = (Get-UnixNow) }
    $r = Invoke-Exe -File (Join-Path $env:WINDIR 'System32\schtasks.exe') -Arguments @('/run', '/tn', 'ClaudeGuard-Elevated') -TimeoutSec 30
    if ($r.Code -ne 0) { return @{ ok = $false; message = '提權工作未安裝或無法啟動：' + ($r.Out + $r.Err).Trim() } }
    $until = (Get-UnixNow) + $TimeoutSec
    while ((Get-UnixNow) -lt $until) {
        Start-Sleep -Seconds 2
        try {
            $resp = Read-JsonFile $respPath
            if ($resp -and [string]$resp.id -eq $id) { return @{ ok = [bool]$resp.ok; message = [string]$resp.message } }
        }
        catch { }
    }
    return @{ ok = $false; message = '提權工作逾時' }
}

function Invoke-DesktopUpdate {
    param([string]$Why = '')
    $d = $Script:State.desktop
    if ($Script:Cfg.Desktop.UseWinget) {
        $wg = Get-Command winget.exe -ErrorAction SilentlyContinue
        if ($wg) {
            if (Test-DryRun "winget 升級 $($Script:Cfg.Desktop.WingetId)") { return @{ ok = $true; why = 'dryrun' } }
            $r = Invoke-Exe -File $wg.Path -Arguments @('upgrade', '--id', [string]$Script:Cfg.Desktop.WingetId, '-e', '--silent',
                '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity') -TimeoutSec 900
            Write-GuardLog -Level INFO -Msg "winget 結束碼 $($r.Code)：$(($r.Out + $r.Err).Trim() -replace '\s+', ' ')"
            if ($r.Code -eq 0) { return @{ ok = $true; why = 'winget 完成' } }
        }
    }
    $latest = Get-LatestDesktop -Force
    $url = [string]$latest.url
    if (-not $url) { return @{ ok = $false; why = '查不到安裝檔網址（網路？）' } }
    $fileName = [IO.Path]::GetFileName(([uri]$url).AbsolutePath)
    if (-not $fileName) { $fileName = 'ClaudeSetup.exe' }
    $dest = Join-Path $Script:P.Cache $fileName
    if (Test-DryRun "下載並執行 $fileName") { return @{ ok = $true; why = 'dryrun' } }
    try {
        if (-not (Test-Path -LiteralPath $dest) -or -not (Test-AnthropicSignature $dest)) {
            # 快取只放安裝檔：清掉其他舊版
            Get-ChildItem -LiteralPath $Script:P.Cache -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne $dest } | Remove-Item -Force -ErrorAction SilentlyContinue
            Write-GuardLog -Level ACT -Msg "下載 Desktop 安裝檔 $url"
            $wc = New-Object Net.WebClient
            $wc.Headers['User-Agent'] = "ClaudeGuard/$Script:GuardVersion"
            $wc.DownloadFile($url, $dest)
        }
    }
    catch { return @{ ok = $false; why = "下載失敗：$($_.Exception.Message)" } }
    if (-not (Test-AnthropicSignature $dest)) {
        Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
        return @{ ok = $false; why = '安裝檔簽章不是 Anthropic，已刪除' }
    }
    $d.lastInstallerAt = Get-UnixNow
    $ext = [IO.Path]::GetExtension($dest).ToLowerInvariant()
    if ($ext -in @('.msix', '.msixbundle', '.appx', '.appxbundle')) {
        Write-GuardLog -Level ACT -Msg "安裝 MSIX 套件 $fileName（$Why）"
        try {
            Add-AppxPackage -Path $dest -ForceApplicationShutdown -ErrorAction Stop
            return @{ ok = $true; why = 'MSIX 套件已安裝' }
        }
        catch {
            $m = $_.Exception.Message
            if ($m -match '0x80073D02') { return @{ ok = $false; why = '安裝失敗：檔案使用中（0x80073D02）' } }
            return @{ ok = $false; why = "安裝 MSIX 失敗：$m" }
        }
    }
    Write-GuardLog -Level ACT -Msg "執行 Desktop 安裝檔 $fileName $(@($Script:Cfg.Desktop.InstallerArgs) -join ' ')（$Why）"
    $r = Invoke-Exe -File $dest -Arguments @($Script:Cfg.Desktop.InstallerArgs | Where-Object { $_ }) -TimeoutSec ([int]$Script:Cfg.Desktop.InstallerTimeoutMin * 60)
    $msg = ($r.Out + ' ' + $r.Err).Trim()
    if ($r.TimedOut) { return @{ ok = $false; why = '安裝程式逾時（可能在等人操作；可在 guard.json 設定 Desktop.InstallerArgs）' } }
    if ($msg -match '0x80073D02') { return @{ ok = $false; why = '安裝失敗：檔案使用中（0x80073D02）' } }
    return @{ ok = ($r.Code -eq 0); why = "安裝程式結束碼 $($r.Code) $msg".Trim() }
}

function Get-BackupRoot {
    $r = [string]$Script:Cfg.DeepRepair.BackupRoot
    if (-not $r) { $r = Join-Path $Script:P.Home 'backup' }
    return $r
}

function Get-DirSizeMB {
    param([string]$Dir)
    $sum = [int64]0
    try { foreach ($f in [IO.Directory]::EnumerateFiles($Dir, '*', [IO.SearchOption]::AllDirectories)) { try { $sum += (New-Object IO.FileInfo $f).Length } catch { } } } catch { }
    return [int]($sum / 1MB)
}

function Invoke-Robocopy {
    param([string]$Src, [string]$Dst, [string[]]$ExcludeDirs = @(), [switch]$Move)
    $a = @($Src, $Dst, '/E', '/COPY:DAT', '/R:1', '/W:1', '/XJ', '/NP', '/NFL', '/NDL')
    if ($Move) { $a += '/MOVE' }
    if ($ExcludeDirs.Count -gt 0) { $a += '/XD'; $a += $ExcludeDirs }
    $r = Invoke-Exe -File (Join-Path $env:WINDIR 'System32\robocopy.exe') -Arguments $a -TimeoutSec 1800
    return @{ ok = ($r.Code -ge 0 -and $r.Code -lt 8); code = $r.Code; out = $r.Out }
}

function New-DesktopSnapshot {
    param([string]$Dir, [hashtable]$Facts)
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    try {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        & (Join-Path $env:WINDIR 'System32\icacls.exe') $Dir '/inheritance:r' '/grant:r' "*${sid}:(OI)(CI)F" '/grant:r' '*S-1-5-18:(OI)(CI)F' 2>&1 | Out-Null
    }
    catch { }
    $facts = @{
        at = (Get-UnixNow); install = $Facts.Inst; runningVersion = $Facts.RunningVersion; running = $Facts.Running
        services = @(foreach ($n in @($Script:Cfg.Desktop.Services)) { $s = Get-Service -Name $n -ErrorAction SilentlyContinue; if ($s) { @{ name = $n; status = [string]$s.Status } } })
        pendingReboot = @(Get-PendingReboot)
    }
    Write-JsonFile -Path (Join-Path $Dir 'facts.json') -Obj $facts
    $report = New-Object System.Collections.Generic.List[string]
    foreach ($src in (Get-DesktopDataDirs $Facts.Inst)) {
        $key = [regex]::Replace($src, '[\\/:]+', '_')
        $dst = Join-Path $Dir ('data\' + $key)
        $exclude = @($Script:Cfg.DeepRepair.CacheDirs)
        foreach ($sub in @(Get-ChildItem -LiteralPath $src -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($exclude -contains $sub.Name) { continue }
            $mb = Get-DirSizeMB $sub.FullName
            if ($mb -gt [int]$Script:Cfg.DeepRepair.SkipDirOverMB) {
                $exclude += $sub.FullName
                $report.Add("略過 $($sub.FullName)（$mb MB，超過上限）")
            }
        }
        $r = Invoke-Robocopy -Src $src -Dst $dst -ExcludeDirs $exclude
        $report.Add("備份 $src → $dst：robocopy $($r.code)")
    }
    Write-TextAtomic -Path (Join-Path $Dir 'snapshot.txt') -Text ($report -join "`r`n") -Bom
    Add-GuardEvent "已建立原狀態快照：$Dir"
}

function Move-DesktopCaches {
    param([string]$SnapDir, [hashtable]$Inst)
    foreach ($base in (Get-DesktopDataDirs $Inst)) {
        $key = [regex]::Replace($base, '[\\/:]+', '_')
        foreach ($name in @($Script:Cfg.DeepRepair.CacheDirs)) {
            $src = Join-Path $base $name
            if (-not (Test-Path -LiteralPath $src)) { continue }
            $dst = Join-Path $SnapDir ('quarantine\' + $key + '\' + $name)
            New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
            try { Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop }
            catch {
                [void](Invoke-Robocopy -Src $src -Dst $dst -Move)
                Remove-Item -LiteralPath $src -Recurse -Force -ErrorAction SilentlyContinue
            }
            Write-GuardLog -Level ACT -Msg "已移入隔離區：$src"
        }
    }
    if ($Script:Cfg.DeepRepair.ResetAppData) {
        foreach ($base in (Get-DesktopDataDirs $Inst)) {
            $key = [regex]::Replace($base, '[\\/:]+', '_')
            $dst = Join-Path $SnapDir ('quarantine\appdata-' + $key)
            try {
                Move-Item -LiteralPath $base -Destination $dst -Force -ErrorAction Stop
                Write-GuardLog -Level ACT -Msg "已重設 app 資料（移至 $dst）"
            }
            catch {
                Write-GuardLog -Level WARN -Msg "重設 app 資料失敗：$($_.Exception.Message)"
                continue
            }
            # 你自己寫的設定（例如 MCP 伺服器清單）放回去，不讓重設把它一起帶走
            try {
                New-Item -ItemType Directory -Path $base -Force | Out-Null
                foreach ($keep in @($Script:Cfg.DeepRepair.KeepFiles)) {
                    if (-not $keep) { continue }
                    $f = Join-Path $dst $keep
                    if (Test-Path -LiteralPath $f) {
                        Copy-Item -LiteralPath $f -Destination (Join-Path $base $keep) -Force
                        Write-GuardLog -Level ACT -Msg "已保留 $keep"
                    }
                }
            }
            catch { Write-GuardLog -Level WARN -Msg "放回設定檔失敗（原檔在 $dst）：$($_.Exception.Message)" }
        }
    }
}

function Remove-OldBackups {
    $root = Get-BackupRoot
    if (-not (Test-Path -LiteralPath $root)) { return }
    $keep = [Math]::Max(1, [int]$Script:Cfg.DeepRepair.BackupKeep)
    $dirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    if ($dirs.Count -le $keep) { return }
    foreach ($x in $dirs[$keep..($dirs.Count - 1)]) {
        try { Remove-Item -LiteralPath $x.FullName -Recurse -Force -ErrorAction Stop; Write-GuardLog -Level INFO -Msg "刪除舊快照 $($x.Name)" } catch { }
    }
}

function Get-PendingReboot {
    $r = @()
    try { if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $r += 'CBS' } } catch { }
    try { if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $r += 'WindowsUpdate' } } catch { }
    try {
        $v = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
        if ($v -and $v.PendingFileRenameOperations) { $r += 'FileRename' }
    }
    catch { }
    return $r      # 呼叫端一律用 @(Get-PendingReboot)；不要用 ", $r"（會變成「包著陣列的陣列」，@() 之後永遠有 1 個項目）
}

function Invoke-DeepRepair {
    param([hashtable]$Facts, [string]$Why)
    $d = $Script:State.desktop
    if (-not $d.incident) { $d.incident = (Get-Date -Format 'yyyyMMdd-HHmmss') }
    $snapDir = Join-Path (Get-BackupRoot) ([string]$d.incident)
    $free = Get-FreeGB (Get-BackupRoot)
    if ($free -lt [double]$Script:Cfg.DeepRepair.MinFreeGB) {
        Add-GuardEvent "深度修復略過：磁碟剩餘 $free GB 不足"
        [void](Invoke-Diag)
        return @{ ok = $false; why = '磁碟空間不足，只輸出診斷' }
    }
    Stop-Desktop -Facts $Facts -SkipIdle -Hard -Why "深度修復：$Why"
    if (-not (Test-Path -LiteralPath (Join-Path $snapDir 'facts.json'))) {
        if (Test-DryRun "建立快照 $snapDir") { } else { New-DesktopSnapshot -Dir $snapDir -Facts $Facts }
    }
    if (-not $Script:Cfg.DeepRepair.Armed) {
        Add-GuardEvent '深度修復未啟用（DeepRepair.Armed=false），只做了快照'
        return @{ ok = $false; why = '未啟用' }
    }
    if (Test-DryRun '清除快取並重新安裝 Desktop') { return @{ ok = $true; why = 'dryrun' } }
    Move-DesktopCaches -SnapDir $snapDir -Inst $Facts.Inst
    $inst = Get-DesktopInstall -Refresh
    if ($inst.Type -eq 'MSIX' -and $inst.Status -and $inst.Status -ne 'Ok' -and $inst.Root) {
        try {
            Add-AppxPackage -DisableDevelopmentMode -Register (Join-Path $inst.Root 'AppxManifest.xml') -ErrorAction Stop
            Write-GuardLog -Level ACT -Msg "已重新註冊 MSIX 套件（原狀態 $($inst.Status)）"
        }
        catch { Write-GuardLog -Level WARN -Msg "重新註冊套件失敗：$($_.Exception.Message)" }
    }
    $u = Invoke-DesktopUpdate -Why "深度修復：$Why"
    Remove-OldBackups
    return $u
}

# 執行修復階梯中的一步，並進入驗證階段
function Invoke-DesktopStep {
    param([hashtable]$Facts, [int]$Step, [string]$Why, [switch]$SkipIdle, [switch]$IgnoreCooldown)
    $d = $Script:State.desktop
    $now = Get-UnixNow
    $cfgD = $Script:Cfg.Desktop
    $res = @{ Healthy = $false; WaitSec = 30 }
    if ($Step -lt 1) { $Step = 1 }
    if ($Step -gt 5) { $Step = 1; $d.cycle = [int]$d.cycle + 1 }
    if (-not $IgnoreCooldown) {
        if ($Step -ge 2) {
            $left = [int64]$d.lastDestructiveAt + [int]$cfgD.DestructiveCooldownMin * 60 - $now
            if ($left -gt 0) { $res.WaitSec = [int]$left; $d.pendingStep = $Step; $d.pendingWhy = $Why; return $res }
        }
        if ($Step -eq 4 -and ($now - [int64]$d.lastReinstallAt) -lt [int]$cfgD.ReinstallCooldownMin * 60) { $Step = 3 }
        if ($Step -eq 5 -and ($now - [int64]$d.lastDeepAt) -lt [int]$Script:Cfg.DeepRepair.CooldownMin * 60) {
            if (($now - [int64]$d.lastReinstallAt) -lt [int]$cfgD.ReinstallCooldownMin * 60) { $Step = 3 } else { $Step = 4 }
        }
    }
    $d.pendingStep = 0
    if (-not $d.incident) { $d.incident = (Get-Date -Format 'yyyyMMdd-HHmmss') }
    $label = "R$Step"
    Write-GuardLog -Level ACT -Msg "Desktop 修復 $label：$Why"
    Add-GuardEvent "Desktop $label（$Why）"
    $extra = 0
    switch ($Step) {
        1 { [void](Start-Desktop -Inst $Facts.Inst -Why $Why) }
        2 {
            Stop-Desktop -Facts $Facts -SkipIdle:$SkipIdle -Why $Why
            [void](Start-Desktop -Inst $Facts.Inst -Why $Why)
        }
        3 {
            Stop-Desktop -Facts $Facts -SkipIdle -Hard -Why $Why
            Start-Sleep -Seconds 3
            [void](Start-Desktop -Inst (Get-DesktopInstall -Refresh) -Why $Why)
        }
        4 {
            Stop-Desktop -Facts $Facts -SkipIdle -Hard -Why $Why
            $u = Invoke-DesktopUpdate -Why $Why
            Add-GuardEvent "安裝結果：$($u.why)"
            $d.lastReinstallAt = $now
            $extra = 120
            $snap = Get-ProcSnapshot
            if (-not (Find-DesktopProcs -Snap $snap -Inst (Get-DesktopInstall -Refresh)).Main) { [void](Start-Desktop -Inst (Get-DesktopInstall) -Why $Why) }
        }
        5 {
            $u = Invoke-DeepRepair -Facts $Facts -Why $Why
            Add-GuardEvent "深度修復結果：$($u.why)"
            $d.lastDeepAt = $now
            $d.lastReinstallAt = $now
            $extra = 180
            $snap = Get-ProcSnapshot
            if (-not (Find-DesktopProcs -Snap $snap -Inst (Get-DesktopInstall -Refresh)).Main) { [void](Start-Desktop -Inst (Get-DesktopInstall) -Why $Why) }
        }
    }
    if ($Step -ge 2) { $d.lastDestructiveAt = Get-UnixNow }
    $d.step = $Step
    $d.phase = 'verify'
    $d.summary = "修復中（$label）：$Why"
    $d.lastAction = "$label $Why"
    $d.lastActionAt = Get-UnixNow
    $d.verifyAt = (Get-UnixNow) + [int]$cfgD.StartupGraceSec + $extra
    $res.WaitSec = [int]$cfgD.StartupGraceSec + $extra
    return $res
}

function Step-Desktop {
    param([hashtable]$Snap, [string]$Reason)
    $res = @{ Healthy = $true; WaitSec = 0 }
    $d = $Script:State.desktop
    $cfgD = $Script:Cfg.Desktop
    if (-not $cfgD.Enabled) { $d.summary = '未啟用'; return $res }
    if ($d.userOff) { $d.summary = '已依你的指令關閉（desktop-on 可恢復）'; return $res }
    $now = Get-UnixNow
    $f = Get-DesktopFacts -Snap $Snap -RefreshInstall:([string]$d.phase -in @('verify', 'updatewait', 'repair'))
    if ($f.Inst.Type -eq 'None' -and -not $f.Running) {
        # 偵測不到安裝時不升級修復（避免誤停服務、誤重裝）
        $d.summary = '找不到 Claude Desktop 安裝；若裝在特殊位置，請在 guard.json 設定 Desktop.ExePath'
        $d.phase = 'normal'
        $d.pendingStep = 0
        return $res
    }
    $installed = [string]$f.Inst.Version
    $running = [string]$f.RunningVersion
    $parts = [int]$cfgD.VersionParts
    $latest = Get-LatestDesktop -Force:$Script:ForceProbe
    $latestV = [string](Get-Val $latest 'version' '')
    $d.runningVersion = $running
    $d.installedVersion = $installed

    # 1. 讀 log 新增內容，找更新跡象
    $sig = Get-DesktopLogSignals (Read-FileDelta -Path (Get-DesktopLogPath $f.Inst) -Key 'desktop.main')
    if ($sig.Suspect) {
        $d.updateSuspectAt = $now
        $tv = Select-MaxVersion $sig.Versions
        $base = $running
        if (-not $base) { $base = [string]$d.knownRunning }
        if ($tv -and (-not $base -or (Compare-Ver $tv $base $parts) -gt 0)) { $d.updateTarget = $tv }
        Write-GuardLog -Level INFO -Msg ('Desktop log 出現更新訊息：' + (($sig.SuspectLines | Select-Object -First 2) -join ' | '))
    }
    if ($installed -and $d.knownInstalled -and $installed -ne [string]$d.knownInstalled) {
        $d.installChangedAt = $now
        Add-GuardEvent "Desktop 安裝版本 $($d.knownInstalled) → $installed"
    }
    if ($installed) { $d.knownInstalled = $installed }

    # 2. 冷卻中的待辦步驟（若程式已自行恢復，取消重啟類的待辦；更新類保留）
    if ([int]$d.pendingStep -gt 0 -and [string]$d.phase -ne 'verify') {
        $recovered = $f.Running -and ($f.Responding -ne $false) -and ($f.AgeSec -ge [int]$cfgD.StableSec) -and ([int]$d.pendingStep -lt 4)
        if ($recovered) {
            $d.pendingStep = 0
            $d.phase = 'normal'
            Add-GuardEvent 'Desktop 已自行恢復，取消待辦的修復步驟'
        }
        else {
            return (Invoke-DesktopStep -Facts $f -Step ([int]$d.pendingStep) -Why ([string]$d.pendingWhy))
        }
    }

    # 3. 驗證上一步
    if ([string]$d.phase -eq 'verify') {
        if ($now -lt [int64]$d.verifyAt -and -not ($f.Running -and $f.AgeSec -ge [int]$cfgD.StableSec)) {
            $res.Healthy = $false
            $res.WaitSec = [int]([int64]$d.verifyAt - $now)
            $d.summary = "等待啟動（$($d.lastAction)）"
            return $res
        }
        $why = ''
        $ok = $f.Running -and ($f.Responding -ne $false) -and ($f.AgeSec -ge [int]$cfgD.StableSec)
        if (-not $f.Running) { $why = '程式沒有起來' }
        elseif ($f.Responding -eq $false) { $why = '程式無回應' }
        elseif ($f.AgeSec -lt [int]$cfgD.StableSec) { $why = '剛啟動，尚未穩定' }
        $expect = [string]$d.expectVersion
        if ($ok -and $expect -and $running -and (Compare-Ver $running $expect $parts) -lt 0) { $ok = $false; $why = "版本 $running 仍低於 $expect" }
        if ($ok) {
            Add-GuardEvent "Desktop 修復成功（$($d.lastAction)），版本 $running"
            $d.phase = 'normal'; $d.step = 0; $d.cycle = 0; $d.expectVersion = ''; $d.incident = ''
            if ($d.updateTarget -and (Compare-Ver $running ([string]$d.updateTarget) $parts) -ge 0) { $d.updateTarget = ''; $d.updateSuspectAt = 0 }
        }
        elseif ($f.Running -and $f.AgeSec -lt [int]$cfgD.StableSec -and $now -lt [int64]$d.verifyAt + 180) {
            $res.Healthy = $false
            $res.WaitSec = [Math]::Max(10, [int]$cfgD.StableSec - $f.AgeSec)
            $d.summary = '剛啟動，等待穩定'
            return $res
        }
        else {
            Write-GuardLog -Level WARN -Msg "Desktop R$($d.step) 未成功：$why"
            $d.phase = 'repair'
            $next = [int]$d.step + 1
            return (Invoke-DesktopStep -Facts $f -Step $next -Why "R$($d.step) 未成功（$why）")
        }
    }

    # 4. 等待更新完成
    if ([string]$d.phase -eq 'updatewait') {
        if ($f.Running) {
            $d.phase = 'normal'
            Add-GuardEvent "Desktop 更新後已重新啟動，版本 $running"
        }
        else {
            $deadline = [int64]$d.updateDeadline
            if ($f.Updater) { $deadline = [int64]$d.updateMaxDeadline }
            if ($now -lt $deadline) {
                $res.Healthy = $false
                $res.WaitSec = 60
                $d.summary = "更新中，等候至 $(Format-Ts $deadline 'HH:mm')"
                return $res
            }
            $d.phase = 'repair'
            Add-GuardEvent 'Desktop 更新逾時仍未回來，開始修復'
            if ($d.updateTarget) { $d.expectVersion = [string]$d.updateTarget }
            return (Invoke-DesktopStep -Facts $f -Step 3 -Why '更新卡住（程式關閉後沒有回來）')
        }
    }

    # 5. 一般判斷
    if (-not $f.Running) {
        if ($d.softOff -and $Reason -notin @('Event', 'Crash', 'Check')) { $d.summary = '你已手動關閉（推斷）'; return $res }
        $recentSuspect = ($now - [int64]$d.updateSuspectAt) -lt [int]$cfgD.UpdateGraceMin * 60
        if ($cfgD.InferManualQuit -and $sig.CleanQuit -and -not $recentSuspect -and $Reason -notin @('Event', 'Crash', 'Check')) {
            $d.softOff = $true
            Add-GuardEvent 'Desktop 判定為手動關閉，不自動拉起（下次登入或 desktop-on 會恢復）'
            $d.summary = '你已手動關閉（推斷）'
            return $res
        }
        if ($recentSuspect -or $f.Updater) {
            $base = [int64]$d.updateSuspectAt
            if ($base -le 0) { $base = $now }
            $d.phase = 'updatewait'
            $d.updateDeadline = $base + [int]$cfgD.UpdateGraceMin * 60
            $d.updateMaxDeadline = $base + [int]$cfgD.UpdateMaxWaitMin * 60
            Add-GuardEvent "Desktop 因更新關閉，等待更新完成（目標 $($d.updateTarget)）"
            $res.Healthy = $false
            $res.WaitSec = 60
            $d.summary = '更新中'
            return $res
        }
        return (Invoke-DesktopStep -Facts $f -Step 1 -Why '沒有在執行')
    }

    $d.softOff = $false
    $justUpdated = $false
    if ($running -and $d.knownRunning -and $running -ne [string]$d.knownRunning) {
        $justUpdated = $true
        Add-GuardEvent "Desktop 版本 $($d.knownRunning) → $running"
    }
    if ($running) { $d.knownRunning = $running }

    if ($f.Responding -eq $false) {
        if (-not $d.hungSince) { $d.hungSince = $now }
        if (($now - [int64]$d.hungSince) -ge [int]$cfgD.HungSec) {
            $d.hungSince = 0
            return (Invoke-DesktopStep -Facts $f -Step 2 -Why '程式無回應' -SkipIdle)
        }
        $res.Healthy = $false
        $res.WaitSec = 30
        $d.summary = '無回應，觀察中'
        return $res
    }
    $d.hungSince = 0

    if ($installed -and $running -and (Compare-Ver $installed $running $parts) -gt 0) {
        $d.expectVersion = $installed
        return (Invoke-DesktopStep -Facts $f -Step 2 -Why "已安裝 $installed 但執行中仍是 $running（重啟以套用更新）")
    }

    if ($latestV -and $running -and (Compare-Ver $running $latestV $parts) -lt 0) {
        $target = [string]$d.updateTarget
        $updateFailed = $target -and ((Compare-Ver $running $target $parts) -lt 0) -and (($now - [int64]$d.updateSuspectAt) -ge [int]$cfgD.UpdateGraceMin * 60)
        if ($justUpdated -or $updateFailed) {
            $d.expectVersion = $latestV
            return (Invoke-DesktopStep -Facts $f -Step 4 -Why "更新後版本 $running 仍低於最新 $latestV（不等 20 分鐘，直接修復）")
        }
        if (-not $d.outdatedSince) { $d.outdatedSince = $now }
        if (($now - [int64]$d.outdatedSince) -ge [double]$cfgD.OutdatedGraceHours * 3600) {
            $d.expectVersion = $latestV
            [void](Wait-Idle -Pids $f.Pids -Label 'Desktop' -IdleSec ([int]$cfgD.IdleSec))
            return (Invoke-DesktopStep -Facts $f -Step 4 -Why "落後最新版 $latestV 超過 $($cfgD.OutdatedGraceHours) 小時")
        }
    }
    else { $d.outdatedSince = 0 }

    if ($sig.Suspect) { Write-GuardLog -Level INFO -Msg "判定為假訊號：程式仍在執行，版本 $running 未變" }
    $d.summary = '正常'
    return $res
}

#endregion

#region ── Claude Code CLI ────────────────────────────────────────────────

function Find-ClaudeCli {
    $c = [string]$Script:Cfg.Rc.CliPath
    if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    $cands = @(
        (Join-Path $env:USERPROFILE '.local\bin\claude.exe'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\claude.exe'),
        (Join-Path $env:APPDATA 'npm\node_modules\@anthropic-ai\claude-code\bin\claude.exe')
    )
    foreach ($x in $cands) { if (Test-Path -LiteralPath $x) { return $x } }
    foreach ($n in @('claude.exe', 'claude.cmd')) {
        $gc = Get-Command $n -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($gc) { return [string]$gc.Path }
    }
    return ''
}

function Get-CliKind {
    param([string]$Path)
    if ($Path -match '\\WinGet\\') { return 'winget' }
    if ($Path -match '\\npm\\|node_modules') { return 'npm' }
    if ($Path -match '\\\.local\\bin\\') { return 'native' }
    return 'other'
}

function Get-Cli {
    param([switch]$Refresh)
    $c = $Script:State.cli
    if ($Refresh -or -not $c.path -or -not (Test-Path -LiteralPath ([string]$c.path))) {
        $path = Find-ClaudeCli
        $c.path = $path
        $c.kind = Get-CliKind $path
    }
    return [string]$c.path
}

function Get-CliVersion {
    param([string]$Cli)
    if (-not $Cli) { return '' }
    $r = Invoke-Exe -File $Cli -Arguments @('--version') -TimeoutSec 45 -CleanEnv
    $m = [regex]::Match($r.Out + ' ' + $r.Err, '(\d+\.\d+\.\d+)')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function Get-DiskCliVersion {
    param([switch]$Force)
    $c = $Script:State.cli
    $now = Get-UnixNow
    if (-not $Force -and $c.version -and ($now - [int64]$c.versionAt) -lt [int]$Script:Cfg.Rc.CliCheckEveryMin * 60) { return [string]$c.version }
    $v = Get-CliVersion (Get-Cli)
    if ($v) { $c.version = $v; $c.versionAt = $now }
    return [string]$c.version
}

function Get-AuthStatus {
    param([string]$Cli)
    $res = @{ ok = $null; method = ''; text = '' }
    if (-not $Cli) { return $res }
    $r = Invoke-Exe -File $Cli -Arguments @('auth', 'status') -TimeoutSec 45 -CleanEnv
    $res.text = (($r.Out + ' ' + $r.Err).Trim() -replace '\s+', ' ')
    try {
        $j = ConvertFrom-Json -InputObject $r.Out -ErrorAction Stop
        $res.method = [string]$j.authMethod
        $res.ok = ($r.Code -eq 0 -and $res.method -eq 'claude.ai')
    }
    catch {
        if ($r.Code -eq 0) { $res.ok = $true }
        elseif ($res.text -match 'unknown command|error: unknown|Did you mean') { $res.ok = $null }
        else { $res.ok = $false }
    }
    return $res
}

function Update-Cli {
    param([string]$Why = '')
    $cli = Get-Cli -Refresh
    if (-not $cli) { return '找不到 Claude Code CLI（請先安裝：irm https://claude.ai/install.ps1 | iex）' }
    $before = Get-CliVersion $cli
    if (Test-DryRun "更新 Claude Code CLI（$Why）") { return 'dryrun' }
    $kind = [string]$Script:State.cli.kind
    $msg = ''
    if ($kind -eq 'winget') {
        # winget 版執行中的 exe 會被鎖住：先停 RC 伺服器
        $servers = @(Get-RcServers)
        foreach ($srv in $servers) { [void](Stop-RcServer -Name $srv.Name) }
        $wg = Get-Command winget.exe -ErrorAction SilentlyContinue
        if ($wg) {
            $r = Invoke-Exe -File $wg.Path -Arguments @('upgrade', '--id', 'Anthropic.ClaudeCode', '-e', '--silent', '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity') -TimeoutSec 900
            $msg = "winget 結束碼 $($r.Code)"
        }
        else { $msg = '找不到 winget' }
        foreach ($srv in $servers) { if (-not (Get-Val $Script:State.rc[$srv.Name] 'off' $false)) { [void](Start-RcServer -Name $srv.Name) } }
    }
    else {
        $r = Invoke-Exe -File $cli -Arguments @('update') -TimeoutSec 600 -CleanEnv
        $msg = (($r.Out + ' ' + $r.Err).Trim() -replace '\s+', ' ')
    }
    $after = Get-DiskCliVersion -Force
    Write-GuardLog -Level INFO -Msg "CLI 更新（$Why）：$before → $after；$msg"
    if ($after -and $before -and $after -ne $before) {
        Add-GuardEvent "Claude Code CLI $before → $after，RC 伺服器將在閒置時重啟"
        return "CLI $before → $after"
    }
    return "CLI 維持 $after（$msg）"
}

#endregion

#region ── Remote Control 伺服器 ───────────────────────────────────────────

function Test-ValidName {
    param([string]$Name)
    return ($Name -match '^[a-z0-9][a-z0-9_-]{0,39}$')
}

function Get-RcServers {
    $list = New-Object System.Collections.ArrayList
    $seen = @{}
    $root = [string]$Script:Cfg.Rc.ProjectsRoot
    $all = @()
    foreach ($s in @($Script:Cfg.Rc.Servers)) { if ($s -is [hashtable]) { $all += , @{ Src = $s; Dynamic = $false } } }
    $dyn = $null
    try { $dyn = Read-JsonFile $Script:P.Projects } catch { }
    if ($dyn -is [hashtable] -and $dyn.projects) { foreach ($s in @($dyn.projects)) { if ($s -is [hashtable]) { $all += , @{ Src = $s; Dynamic = $true } } } }
    foreach ($e in $all) {
        $s = $e.Src
        $name = ([string]$s.Name).ToLowerInvariant()
        if (-not (Test-ValidName $name) -or $seen.ContainsKey($name)) { continue }
        $seen[$name] = $true
        $dir = [string]$s.Dir
        if (-not $dir) { if ($name -eq 'main' -or -not $e.Dynamic) { $dir = $root } else { $dir = Join-Path $root $name } }
        $title = [string]$s.Title
        if (-not $title) { $title = "$env:COMPUTERNAME $name" }
        $enabled = $true
        if ($s.Contains('Enabled') -and $null -ne $s.Enabled) { $enabled = [bool]$s.Enabled }
        [void]$list.Add(@{
                Name = $name; Dir = $dir; Title = $title; PermissionMode = [string]$s.PermissionMode
                Spawn = [string]$s.Spawn; Capacity = [int]$s.Capacity; ExtraArgs = @($s.ExtraArgs | Where-Object { $_ }); Enabled = $enabled; Dynamic = $e.Dynamic
                LaunchMode = [string]$s.LaunchMode
            })
    }
    # 逐一輸出（呼叫端用 @() 收集），才能直接接 Where-Object
    return $list.ToArray()
}

function Get-RcPaths {
    param([hashtable]$Srv)
    $b = Join-Path $Script:P.RcDir $Srv.Name
    return @{ Spec = "$b.spec"; Out = "$b.out.log"; Debug = "$b.debug.log"; Run = "$b.run"; Stop = "$b.stop"; Kick = "$b.kick"; Pong = "$b.pong"; Task = "ClaudeGuard-RC-$($Srv.Name)" }
}

function Get-RcArgs {
    param([hashtable]$Srv, [hashtable]$Paths)
    $a = New-Object System.Collections.Generic.List[string]
    $a.Add('remote-control')
    $a.Add('--name'); $a.Add([string]$Srv.Title)
    $mode = [string]$Srv.PermissionMode
    if (-not $mode) { $mode = [string]$Script:Cfg.Rc.DefaultPermissionMode }
    if ($mode) { $a.Add('--permission-mode'); $a.Add($mode) }
    $a.Add('--debug-file'); $a.Add($Paths.Debug)
    if ($Srv.Spawn) { $a.Add('--spawn'); $a.Add([string]$Srv.Spawn) }
    if ([int]$Srv.Capacity -gt 0) { $a.Add('--capacity'); $a.Add([string]$Srv.Capacity) }
    foreach ($x in (@($Script:Cfg.Rc.ExtraArgs) + @($Srv.ExtraArgs))) { if ($x -and -not $a.Contains([string]$x)) { $a.Add([string]$x) } }
    return , $a.ToArray()
}

# 設定指定的啟動方式（伺服器 > Rc.LaunchMode）；auto 或空白回傳 ''
function Get-RcFixedLaunchMode {
    param([hashtable]$Srv)
    foreach ($m in @([string]$Srv.LaunchMode, [string]$Script:Cfg.Rc.LaunchMode)) {
        if ($m -and $m -ne 'auto' -and $Script:LaunchModes -contains $m) { return $m }
    }
    return ''
}

function Get-RcLaunchMode {
    param([hashtable]$Srv)
    $fixed = Get-RcFixedLaunchMode $Srv
    if ($fixed) { return $fixed }
    $s = Get-Val $Script:State.rc $Srv.Name $null
    $m = [string](Get-Val $s 'launchMode' '')
    if ($Script:LaunchModes -contains $m) { return $m }
    return 'pipe'
}

# 子程序一啟動就結束（少於 QuickExitSec 秒）連續數次、又沒有可辨識的錯誤：
# 多半是啟動方式不相容（stdin 一 EOF 就結束、或需要終端機），自動換下一種。回傳 $true 表示已換
function Update-RcLaunchMode {
    param([hashtable]$Srv, [hashtable]$Run, [hashtable]$S)
    $now = Get-UnixNow
    $quick = [int]$Script:Cfg.Rc.QuickExitSec
    if ([string]$Run.state -eq 'backoff' -and [int64]$Run.lastexitat -gt [int64]$S.lastSeenExitAt) {
        $S.lastSeenExitAt = [int64]$Run.lastexitat
        $ran = [int64]$Run.lastexitat - [int64]$Run.started
        if ($ran -ge 0 -and $ran -lt $quick) { $S.quickExits = [int]$S.quickExits + 1 } else { $S.quickExits = 0 }
    }
    elseif ([string]$Run.state -eq 'running' -and [int64]$Run.started -gt 0 -and ($now - [int64]$Run.started) -ge 600) {
        $S.quickExits = 0
        $S.launchModeOk = Get-RcLaunchMode $Srv
    }
    if ((Get-RcFixedLaunchMode $Srv) -or [int]$S.quickExits -lt [int]$Script:Cfg.Rc.QuickExitsToSwitch) { return $false }
    if ($S.problem -and [int64]$S.problem.at -ge [int64]$Run.started) { return $false }   # 已知原因（未信任、未登入…），換方式也沒用
    if (-not (Test-Internet)) { return $false }                                         # 離線造成的結束不算
    $cur = Get-RcLaunchMode $Srv
    $i = [array]::IndexOf($Script:LaunchModes, $cur)
    $next = $Script:LaunchModes[($i + 1) % $Script:LaunchModes.Count]
    $S.quickExits = 0
    if (Test-DryRun "RC $($Srv.Name) 啟動方式 $cur → $next") { return $false }
    $S.launchMode = $next
    Add-GuardEvent "RC $($Srv.Name) 連續 $($Script:Cfg.Rc.QuickExitsToSwitch) 次啟動後立即結束，啟動方式 $cur → $next"
    return $true
}

# 監督程式在每次啟動子程序時寫入標記；只看最後一次啟動之後的輸出，避免上一個子程序的錯誤被算到新的頭上
function Get-TextAfterLastStart {
    param([string]$Text)
    if (-not $Text) { return '' }
    $i = $Text.LastIndexOf($Script:SupervisorStartMarker)
    if ($i -lt 0) { return $Text }
    return $Text.Substring($i)
}

function Get-RcSpecText {
    param([hashtable]$Srv, [string]$Cli)
    $p = Get-RcPaths $Srv
    $mode = Get-RcLaunchMode $Srv
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('# ClaudeGuard 自動產生；要修改請改 guard.json')
    $lines.Add("exe=$Cli")
    $lines.Add("cwd=$($Srv.Dir)")
    $lines.Add("log=$($p.Out)")
    $lines.Add("maxlogmb=$([int]$Script:Cfg.Rc.MaxLogMB)")
    $lines.Add('restart=1')
    if ($mode -eq 'console') { $lines.Add('console=1') } else { $lines.Add('console=0') }
    if ($mode -eq 'pipe-keep') { $lines.Add('stdin=keep') } else { $lines.Add('stdin=close') }
    $lines.Add('backoff=' + (@($Script:Cfg.Rc.Backoff) -join ','))
    $lines.Add("stopfile=$($p.Stop)")
    $lines.Add("runfile=$($p.Run)")
    $lines.Add("kickfile=$($p.Kick)")
    $lines.Add("rotate=$($p.Debug)")
    foreach ($u in @($Script:Cfg.Rc.UnsetEnv)) { if ($u) { $lines.Add("unset=$u") } }
    $lines.Add('env=NO_COLOR=1')
    foreach ($x in (Get-RcArgs -Srv $Srv -Paths $p)) { $lines.Add("arg=$x") }
    return ($lines -join "`r`n") + "`r`n"
}

function Write-RcSpec {
    param([hashtable]$Srv, [string]$Cli)
    $p = Get-RcPaths $Srv
    $text = Get-RcSpecText -Srv $Srv -Cli $Cli
    $old = ''
    if (Test-Path -LiteralPath $p.Spec) { $old = [IO.File]::ReadAllText($p.Spec, [Text.Encoding]::UTF8) }
    if ($old -ne $text) {
        if (-not (Test-Path -LiteralPath $Srv.Dir)) { New-Item -ItemType Directory -Path $Srv.Dir -Force | Out-Null }
        Write-TextAtomic -Path $p.Spec -Text $text
        return $true
    }
    return $false
}

function Read-RunFile {
    param([string]$Path)
    $r = @{ state = ''; pid = 0; started = 0; restarts = 0; lastexit = ''; lastexitat = 0; next = 0; supervisor = 0; updated = 0 }
    if (-not (Test-Path -LiteralPath $Path)) { return $r }
    try {
        foreach ($line in [IO.File]::ReadAllLines($Path)) {
            $i = $line.IndexOf('=')
            if ($i -le 0) { continue }
            $k = $line.Substring(0, $i)
            $v = $line.Substring($i + 1)
            if ($k -in @('pid', 'restarts', 'supervisor')) { $n = 0; [void][int]::TryParse($v, [ref]$n); $r[$k] = $n }
            elseif ($k -in @('started', 'lastexitat', 'next', 'updated')) { $n = [int64]0; [void][int64]::TryParse($v, [ref]$n); $r[$k] = $n }
            else { $r[$k] = $v }
        }
    }
    catch { }
    return $r
}

function Test-SupervisorAlive {
    param([hashtable]$Run)
    $sp = [int]$Run.supervisor
    if ($sp -le 0) { return $false }
    $p = Get-Process -Id $sp -ErrorAction SilentlyContinue
    return ($null -ne $p -and $p.ProcessName -eq 'hiddenrun')
}

function Get-TaskUser {
    return [Security.Principal.WindowsIdentity]::GetCurrent().Name
}

function New-GuardSettings {
    param([TimeSpan]$Limit, [int]$RestartCount = 0)
    $a = @{
        AllowStartIfOnBatteries    = $true
        DontStopIfGoingOnBatteries = $true
        StartWhenAvailable         = $true
        MultipleInstances          = 'IgnoreNew'
        ExecutionTimeLimit         = $Limit
    }
    if ($RestartCount -gt 0) { $a.RestartCount = $RestartCount; $a.RestartInterval = (New-TimeSpan -Minutes 1) }
    return (New-ScheduledTaskSettingsSet @a)
}

# 多台 RC 伺服器同時啟動會同時寫 ~/.claude.json（Claude 自己的檔案）：依名稱錯開 40–90 秒（main 固定 30 秒）
function Get-RcStartDelaySec {
    param([string]$Name)
    if ($Name -eq 'main') { return 30 }
    $sum = 0
    foreach ($c in $Name.ToCharArray()) { $sum += [int]$c }
    return (40 + ($sum % 6) * 10)
}

function Register-RcTask {
    param([hashtable]$Srv)
    $p = Get-RcPaths $Srv
    $user = Get-TaskUser
    $action = New-ScheduledTaskAction -Execute $Script:P.Helper -Argument (ConvertTo-ArgString @('exec', '--spec', $p.Spec)) -WorkingDirectory $Script:P.Home
    $trig = New-ScheduledTaskTrigger -AtLogOn -User $user
    $trig.Delay = 'PT{0}S' -f (Get-RcStartDelaySec $Srv.Name)
    $prin = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $set = New-GuardSettings -Limit ([TimeSpan]::Zero) -RestartCount 999
    Register-ScheduledTask -TaskName $p.Task -TaskPath '\' -Action $action -Trigger $trig -Principal $prin -Settings $set `
        -Description "ClaudeGuard：Remote Control 伺服器 $($Srv.Name)（$($Srv.Dir)）" -Force | Out-Null
    Write-GuardLog -Level ACT -Msg "已註冊排程工作 $($p.Task)"
}

# 距離上一次啟動 RC 伺服器不足 $Script:RcLaunchGapSec 秒就等到滿；並記下這次的啟動時間
function Wait-RcLaunchGap {
    $gap = $Script:RcLaunchGapSec - ((Get-UnixNow) - [int64]$Script:LastRcLaunchAt)
    if ($gap -gt 0 -and $gap -le $Script:RcLaunchGapSec) { Start-Sleep -Seconds $gap }
    $Script:LastRcLaunchAt = Get-UnixNow
}

function Start-RcTask {
    param([hashtable]$Srv)
    $p = Get-RcPaths $Srv
    if (Test-DryRun "啟動排程工作 $($p.Task)") { return }
    if (Test-SupervisorAlive (Read-RunFile $p.Run)) { return }   # 已在監督中，不重複啟動
    $t = Get-ScheduledTask -TaskName $p.Task -ErrorAction SilentlyContinue
    if (-not $t) { Register-RcTask -Srv $Srv; $t = Get-ScheduledTask -TaskName $p.Task -ErrorAction SilentlyContinue }
    if ($t -and [string]$t.State -eq 'Running') {
        # 工作顯示執行中但監督程式已不在：先結束再啟動
        Stop-ScheduledTask -TaskName $p.Task -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
    Start-ScheduledTask -TaskName $p.Task -ErrorAction Stop
    Write-GuardLog -Level ACT -Msg "已啟動 $($p.Task)"
}

function Stop-RcServer {
    param([string]$Name, [switch]$KeepOff)
    $srv = @(Get-RcServers | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1
    if (-not $srv) { return "找不到 RC 伺服器 $Name" }
    $p = Get-RcPaths $srv
    $s = Get-SubDict $Script:State.rc $srv.Name
    if ($KeepOff) { $s.off = $true }
    if (Test-DryRun "停止 RC $Name") { return 'dryrun' }
    New-Item -ItemType File -Path $p.Stop -Force | Out-Null
    $run = Read-RunFile $p.Run
    # runfile 可能是上次留下的舊檔：PID 要確認還是監督程式當初啟動的那個子程序才處理
    $child = [int]$run.pid
    if ($child -gt 0 -and (Test-ProcStartedUnix -ProcId $child -Unix ([int64]$run.started))) {
        [void](Wait-PidsExit -Pids @($child) -Seconds 40)
        if (Test-ProcStartedUnix -ProcId $child -Unix ([int64]$run.started)) { Stop-PidTree -ProcId $child -Force }
    }
    Add-GuardEvent "RC $Name 已停止$(if ($KeepOff) { '並保持停止（rc-on 可恢復）' })"
    return "RC $Name 已停止"
}

function Start-RcServer {
    param([string]$Name)
    $srv = @(Get-RcServers | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1
    if (-not $srv) { return "找不到 RC 伺服器 $Name" }
    $p = Get-RcPaths $srv
    $s = Get-SubDict $Script:State.rc $srv.Name
    $s.off = $false
    Remove-Item -LiteralPath $p.Stop -Force -ErrorAction SilentlyContinue
    $cli = Get-Cli
    if (-not $cli) { return '找不到 Claude Code CLI' }
    [void](Write-RcSpec -Srv $srv -Cli $cli)
    $run = Read-RunFile $p.Run
    if (Test-SupervisorAlive $run) { New-Item -ItemType File -Path $p.Kick -Force | Out-Null }
    else { Start-RcTask -Srv $srv }
    return "RC $Name 已啟動"
}

function Restart-RcServer {
    param([hashtable]$Srv, [string]$Why, [switch]$IgnoreLimit)
    $s = Get-SubDict $Script:State.rc $Srv.Name
    $p = Get-RcPaths $Srv
    $now = Get-UnixNow
    $recent = @(@(Get-Val $s 'restartTimes' @()) | Where-Object { ($now - [int64]$_) -lt 3600 })
    if (-not $IgnoreLimit -and $recent.Count -ge [int]$Script:Cfg.Rc.MaxRestartsPerHour) {
        if (-not $s.limitLogged -or ($now - [int64]$s.limitLogged) -gt 1800) {
            Add-GuardEvent "RC $($Srv.Name) 一小時內已重啟 $($recent.Count) 次，暫停自動重啟（原因：$Why）"
            $s.limitLogged = $now
        }
        return $false
    }
    if (Test-DryRun "重啟 RC $($Srv.Name)（$Why）") { return $true }
    Write-GuardLog -Level ACT -Msg "重啟 RC $($Srv.Name)：$Why"
    $run = Read-RunFile $p.Run
    $child = [int]$run.pid
    $startedAt = [int64]$run.started
    if ($child -gt 0 -and (Test-ProcStartedUnix -ProcId $child -Unix $startedAt)) {
        # 先送 Ctrl+C：伺服器正常結束，會話不封存，同目錄重啟即可接回（官方：約 4 小時內）
        [void](Invoke-Helper -Arguments @('ctrlc', [string]$child, '--wait', '20') -TimeoutSec 30)
        if (Test-ProcStartedUnix -ProcId $child -Unix $startedAt) { Stop-PidTree -ProcId $child -Force }
    }
    if (Test-SupervisorAlive $run) { New-Item -ItemType File -Path $p.Kick -Force | Out-Null }
    else { Start-RcTask -Srv $Srv }
    $s.restartTimes = @($recent + @($now))
    $s.lastRestartAt = $now
    $s.lastRestartWhy = $Why
    $s.softSince = 0
    $s.noConnSince = 0
    Add-GuardEvent "RC $($Srv.Name) 重啟（$Why）"
    return $true
}

function Find-RcSessionId {
    param([string]$Text)
    if (-not $Text) { return '' }
    $ms = [regex]::Matches($Text, $Script:SessionUrlRegex)
    if ($ms.Count -gt 0) { return $ms[$ms.Count - 1].Groups[1].Value }
    return ''
}

function Get-RcFatal {
    param([string]$Text)
    if (-not $Text) { return $null }
    $hit = $null
    foreach ($line in ($Text -split "`r?`n")) {
        foreach ($f in $Script:RcFatal) {
            if ($line -match $f.Re) { $hit = @{ code = $f.Code; hint = $f.Hint; line = $line.Trim(); at = (Get-UnixNow) } }
        }
    }
    return $hit
}

function Invoke-RcE2E {
    param([hashtable]$Srv, [string]$Cli)
    $s = Get-SubDict $Script:State.rc $Srv.Name
    $p = Get-RcPaths $Srv
    $cfgE = $Script:Cfg.Rc.E2E
    $now = Get-UnixNow
    $res = @{ ok = $null; why = '' }
    if (-not $cfgE.Enabled) { $res.why = '未啟用'; return $res }
    if ([int64]$s.e2eUnsupportedUntil -gt $now) { $res.why = "此 CLI 不支援（$($s.e2eUnsupportedWhy)）"; return $res }
    $sid = [string]$cfgE.SessionId
    if (-not $sid) { $sid = [string]$s.sessionId }
    if (-not $sid) { $res.why = '還沒取得會話 ID'; return $res }
    if (Test-DryRun "端對端測試 RC $($Srv.Name)") { $res.ok = $true; $res.why = 'dryrun'; return $res }
    $nonce = [guid]::NewGuid().ToString('N').Substring(0, 12)
    Remove-Item -LiteralPath $p.Pong -Force -ErrorAction SilentlyContinue
    # 只有免核准模式才要求會話寫檔；其他模式寫檔要在手機核准，每次測試都會打擾你，所以只要求回覆 OK
    $needsTool = ((Get-RcEffectivePermMode $Srv) -eq 'bypassPermissions')
    if ($needsTool) {
        $msg = "[ClaudeGuard 連線測試 $nonce] 這是自動化的 Remote Control 端對端測試。請只做一件事：把字串 $nonce 原樣寫入檔案 $($p.Pong)（覆寫，不要加其他內容），完成後只回覆 OK。不要做其他動作，也不要修改其他檔案。"
    }
    else {
        $msg = "[ClaudeGuard 連線測試 $nonce] 這是自動化的 Remote Control 端對端測試。請只回覆 OK，不要執行任何工具，也不要修改任何檔案。"
    }
    Write-GuardLog -Level ACT -Msg "送出端對端測試到 $sid（RC $($Srv.Name)）"
    # 在獨立資料夾執行送訊息的 CLI，它若留下自己的紀錄也不會混進伺服器的對話紀錄
    $probeDir = Join-Path $Script:P.Home 'probe'
    if (-not (Test-Path -LiteralPath $probeDir)) { New-Item -ItemType Directory -Path $probeDir -Force | Out-Null }
    $r = Invoke-Exe -File $Cli -Arguments @('-p', $msg, '--cloud', $sid, '--output-format', 'json') -TimeoutSec 90 -CleanEnv -WorkDir $probeDir
    $sent = $false
    $errText = (($r.Out + ' ' + $r.Err).Trim() -replace '\s+', ' ')
    try {
        $j = ConvertFrom-Json -InputObject $r.Out -ErrorAction Stop
        $sent = [bool]$j.ok
        if (-not $sent -and $j.error) { $errText = [string]$j.error }
    }
    catch { $sent = ($r.Code -eq 0 -and $r.Out -match 'Sent to') }
    $s.e2eAt = $now
    if (-not $sent) {
        if ($errText -match 'not found|archived') { $s.sessionId = ''; $res.why = "會話不存在或已封存：$errText" }
        elseif ($errText -match 'not supported|not a cloud session|isn.t a cloud|only.+cloud|not enabled|unknown option|Attaching') {
            $s.e2eUnsupportedUntil = $now + [int]$cfgE.RetryUnsupportedHours * 3600
            $s.e2eUnsupportedWhy = $errText
            $res.why = "不支援：$errText"
        }
        else { $res.ok = $false; $res.why = "送出失敗：$errText" }
        $s.e2e = @{ at = $now; ok = $res.ok; why = $res.why }
        return $res
    }
    # 兩種證據：
    #   1. 對話紀錄出現測試碼：訊息已經由 RC 連線送進本機會話（通過）
    #   2. 回覆檔出現測試碼：會話也執行了工具（完整來回；只有免核准模式才會要求）
    # 只要求 1：非免核准模式不會要求寫檔，免核准模式下寫檔也可能被擋
    $until = (Get-UnixNow) + [int]$cfgE.WaitSec
    $deliveredAt = [int64]0
    while ((Get-UnixNow) -lt $until) {
        Start-Sleep -Seconds 4
        if (Test-Path -LiteralPath $p.Pong) {
            $txt = ''
            try { $txt = [IO.File]::ReadAllText($p.Pong) } catch { }
            if ($txt -match $nonce) {
                $res.ok = $true
                $res.why = "收到回覆（$((Get-UnixNow) - $now) 秒）"
                $s.e2e = @{ at = $now; ok = $true; why = $res.why }
                return $res
            }
        }
        if ($deliveredAt -eq 0 -and (Test-NonceInTranscripts -ProjectDir $Srv.Dir -Nonce $nonce -SinceUnix $now)) {
            $deliveredAt = Get-UnixNow
            if (-not $needsTool) { break }
            $until = [Math]::Min($until, $deliveredAt + 45)   # 已送達：再等一下回覆檔即可
        }
    }
    if ($deliveredAt -gt 0) {
        $res.ok = $true
        if ($needsTool) { $res.why = "訊息已送達本機會話（$($deliveredAt - $now) 秒），未收到檔案回覆" }
        else { $res.why = "訊息已送達本機會話（$($deliveredAt - $now) 秒）" }
    }
    else {
        $res.ok = $false
        $res.why = "訊息已送出，但 $($cfgE.WaitSec) 秒內沒有送達本機會話"
    }
    $s.e2e = @{ at = $now; ok = $res.ok; why = $res.why }
    return $res
}

function Limit-DebugLog {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return }
        $max = [int64]$Script:Cfg.Rc.MaxDebugMB * 1MB
        $fi = New-Object IO.FileInfo $Path
        if ($fi.Length -le $max) { return }
        # 伺服器以附加模式寫入：保留尾端 2MB 到 .1，再截斷原檔
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $keep = [int][Math]::Min($fs.Length, 2MB)
            [void]$fs.Seek($fs.Length - $keep, [IO.SeekOrigin]::Begin)
            $buf = New-Object byte[] $keep
            $n = $fs.Read($buf, 0, $keep)
            if ($n -lt $buf.Length) {
                $tmp = New-Object byte[] ([Math]::Max(0, $n))
                [Array]::Copy($buf, $tmp, [Math]::Max(0, $n))
                $buf = $tmp
            }
            [IO.File]::WriteAllBytes($Path + '.1', $buf)
            $fs.SetLength(0)
        }
        finally { $fs.Dispose() }
        $logs = Get-SubDict $Script:State 'logs'
        foreach ($k in @($logs.Keys)) { if ($k -like 'rc.*.debug') { $logs.Remove($k) } }
        Write-GuardLog -Level INFO -Msg "RC debug log 超過上限，已截斷：$Path"
    }
    catch { Write-GuardLog -Level WARN -Msg "截斷 debug log 失敗：$($_.Exception.Message)" }
}

function Step-RcServer {
    param([hashtable]$Srv, [hashtable]$Snap, [string]$Cli, [string]$Reason)
    $res = @{ Healthy = $true; WaitSec = 0 }
    $s = Get-SubDict $Script:State.rc $Srv.Name
    $p = Get-RcPaths $Srv
    $cfgR = $Script:Cfg.Rc
    $now = Get-UnixNow
    if (-not $Srv.Enabled) { $s.summary = '已停用（guard.json）'; $s.status = 'OFF'; return $res }
    if ($s.off) { $s.summary = '已依你的指令停止（rc-on 可恢復）'; $s.status = 'OFF'; return $res }
    if (-not $Cli) {
        $s.status = 'NEEDS-USER'
        $s.problem = @{ code = 'cli'; hint = '找不到 Claude Code CLI：irm https://claude.ai/install.ps1 | iex，然後 claude auth login'; at = $now }
        $s.summary = $s.problem.hint
        return $res
    }
    if (-not (Test-Path -LiteralPath $Script:P.Helper)) {
        $s.status = 'NEEDS-USER'
        $s.problem = @{ code = 'helper'; hint = '找不到 hiddenrun.exe，請重跑 install.ps1'; at = $now }
        $s.summary = $s.problem.hint
        return $res
    }

    if (Write-RcSpec -Srv $Srv -Cli $Cli) {
        Write-GuardLog -Level INFO -Msg "RC $($Srv.Name) 設定已更新"
        if ($s.pid) { $s.needsRestart = '設定變更' }
    }
    $run = Read-RunFile $p.Run
    $supAlive = Test-SupervisorAlive $run
    # 工作是否已註冊（每小時查一次）
    if (-not $supAlive -or ($now - [int64]$s.taskCheckedAt) -gt 3600) {
        $t = Get-ScheduledTask -TaskName $p.Task -ErrorAction SilentlyContinue
        if (-not $t -and -not (Test-DryRun "註冊 $($p.Task)")) { Register-RcTask -Srv $Srv }
        $s.taskCheckedAt = $now
    }
    if (-not $supAlive) {
        if (Test-Path -LiteralPath $p.Stop) { Remove-Item -LiteralPath $p.Stop -Force -ErrorAction SilentlyContinue }
        $s.status = 'STARTING'
        $s.summary = '監督程式未執行，啟動中'
        if (($now - [int64]$s.lastTaskStartAt) -gt 60) {
            # 多台伺服器同時啟動會同時寫 ~/.claude.json：相隔至少 20 秒
            Wait-RcLaunchGap
            try { Start-RcTask -Srv $Srv; $s.lastTaskStartAt = $now }
            catch { Write-GuardLog -Level ERROR -Msg "啟動 $($p.Task) 失敗：$($_.Exception.Message)" }
        }
        $res.Healthy = $false
        $res.WaitSec = 20
        return $res
    }

    $child = [int]$run.pid
    $childAlive = ($run.state -eq 'running' -and $child -gt 0 -and (Test-PidAlive $child))
    $mode = Get-RcLaunchMode $Srv
    $s.launchModeNow = $mode

    # 新的子程序：先重置紀錄，再讀它的輸出（避免把剛偵測到的錯誤清掉）
    $fresh = $false
    if ($childAlive -and ($child -ne [int]$s.pid -or [int64]$run.started -ne [int64]$s.startedAt)) {
        $fresh = $true
        $s.pid = $child
        $s.startedAt = [int64]$run.started
        $s.cliVersion = Get-DiskCliVersion -Force
        $s.verifyPending = $true
        $s.e2eTries = 0
        $s.noConnSince = 0
        $s.noConnLastObs = 0
        $s.softSince = 0
        $s.deadAt = 0
        $s.problem = $null
        $s.needsRestart = ''
        Add-GuardEvent "RC $($Srv.Name) 已啟動 pid=$child（CLI $($s.cliVersion)，啟動方式 $mode）"
    }

    # 讀輸出：會話網址、需要人處理的錯誤、要求更新 CLI。
    # 錯誤只看最後一次啟動之後的部分；主控台模式沒有輸出檔，改看 debug log
    $outText = Read-FileDelta -Path $p.Out -Key "rc.$($Srv.Name).out"
    Limit-DebugLog $p.Debug
    $dbg = Read-FileDelta -Path $p.Debug -Key "rc.$($Srv.Name).debug" -FirstTailKB 256 -MaxReadKB 4096
    $sid = Find-RcSessionId $outText
    if (-not $sid) { $sid = Find-RcSessionId $dbg }
    if ($sid -and $sid -ne [string]$s.sessionId) { $s.sessionId = $sid; Add-GuardEvent "RC $($Srv.Name) 會話：https://claude.ai/code/$sid" }
    $fatal = Get-RcFatal (Get-TextAfterLastStart $outText)
    if (-not $fatal -and $mode -eq 'console') { $fatal = Get-RcFatal $dbg }
    if ($fatal) { $s.problem = $fatal; Write-GuardLog -Level WARN -Msg "RC $($Srv.Name) 需要處理：$($fatal.line)" }
    if (($outText -match $Script:RcUpdateNeededRegex -or ($mode -eq 'console' -and $dbg -match $Script:RcUpdateNeededRegex)) -and ($now - [int64]$s.cliUpdateAt) -gt 3600) {
        $s.cliUpdateAt = $now
        Add-GuardEvent "RC $($Srv.Name) 要求更新 CLI"
        [void](Update-Cli -Why 'RC 回報需要更新')
        $s.needsRestart = 'CLI 已更新'
    }

    # 啟動方式：連續快速結束時自動換下一種（立刻生效：改寫 spec 並跳過退避）
    if (Update-RcLaunchMode -Srv $Srv -Run $run -S $s) {
        [void](Write-RcSpec -Srv $Srv -Cli $Cli)
        New-Item -ItemType File -Path $p.Kick -Force | Out-Null
        $mode = Get-RcLaunchMode $Srv
        $s.launchModeNow = $mode
    }

    if (-not $childAlive) {
        $s.status = 'BACKOFF'
        $s.summary = "子程序未執行（上次結束碼 $($run.lastexit)，$(Format-Ts $run.next 'HH:mm:ss') 重試；啟動方式 $mode）"
        if ($s.problem -and [int64]$s.problem.at -ge [int64]$run.started) {
            $s.status = 'NEEDS-USER'
            $s.summary = [string]$s.problem.hint
            return $res     # 重啟無法解決；不讓修復迴圈空轉
        }
        $res.Healthy = $false
        $res.WaitSec = [int][Math]::Max(10, [Math]::Min(120, [int64]$run.next - $now + 5))
        return $res
    }

    # P2：程序樹有沒有已建立的對外連線。沒有的話短時間內連續觀察，避免單次快照誤判
    $tree = Get-Descendants -Snap $Snap -RootPid $child
    $conns = Get-NetConnPids
    $nConn = @($tree | Where-Object { $conns.ContainsKey([int]$_) }).Count
    $s.connCount = $nConn
    $age = $now - [int64]$s.startedAt
    $noConnPending = $false
    if ($nConn -gt 0) {
        $s.noConnSince = 0
        $s.lastConnAt = $now
        if ($s.problem -and ($now - [int64]$s.problem.at) -gt 120) { $s.problem = $null }
    }
    else {
        if (-not $s.noConnSince -or ($now - [int64]$s.noConnLastObs) -gt 300) { $s.noConnSince = $now }
        $s.noConnLastObs = $now
        $noConnPending = $true
    }

    # P3：debug log。剛換新子程序的這一輪不看「放棄重連」：那多半是上一個子程序留下的
    if ($dbg -and -not $fresh) {
        if ($cfgR.DeadRegex -and $dbg -match [string]$cfgR.DeadRegex) { $s.deadAt = $now; Write-GuardLog -Level WARN -Msg "RC $($Srv.Name) 日誌出現斷線放棄訊息" }
        if ($cfgR.OkRegex -and $dbg -match [string]$cfgR.OkRegex) { $s.lastOkAt = $now; if ([int64]$s.deadAt -lt $now) { $s.deadAt = 0 } }
    }
    $dbgAge = 999999
    if (Test-Path -LiteralPath $p.Debug) { $dbgAge = [int]([DateTime]::UtcNow - (Get-Item -LiteralPath $p.Debug).LastWriteTimeUtc).TotalSeconds }
    $s.debugAge = $dbgAge
    # 這個子程序啟動後是否寫過 debug log；沒寫過就不能用「多久沒動靜」判斷（避免一直重啟）
    $dbgSinceStart = ($dbgAge -le ($age + 5))
    $s.debugSilent = -not $dbgSinceStart

    # 登入狀態（不耗用量）
    if ($Script:ForceProbe -or ($now - [int64]$s.authAt) -ge [int]$cfgR.AuthCheckEveryMin * 60) {
        $a = Get-AuthStatus $Cli
        $s.authAt = $now
        $s.auth = @{ ok = $a.ok; method = $a.method }
        if ($a.ok -eq $false) {
            $s.problem = @{ code = 'login'; hint = "登入狀態異常（$($a.method)）：在本機執行 claude auth login"; line = $a.text; at = $now }
        }
    }

    # 判定
    $hard = ''
    $soft = ''
    if ([int64]$s.noConnSince -gt 0 -and ($now - [int64]$s.noConnSince) -ge [int]$cfgR.NoConnGraceSec -and $age -ge 90) {
        $hard = '沒有任何對外連線'
        if ($mode -eq 'console' -and $s.debugSilent -and $age -ge [int]$cfgR.StartupWaitSec) {
            $s.problem = @{ code = 'prompt'; hint = '伺服器啟動後沒有任何動靜，可能卡在互動提問（信任資料夾、同意 RC、登入）：執行開始功能表「ClaudeGuard RC 首次設定」'; at = $now }
        }
    }
    if ([int64]$s.deadAt -gt 0) { $hard = '日誌顯示重連已放棄' }
    if (-not $hard -and $dbgSinceStart -and $dbgAge -ge [int]$cfgR.StaleMin * 60 -and $age -ge [int]$cfgR.StaleMin * 60) { $soft = "日誌 $([int]($dbgAge / 60)) 分鐘沒有活動" }
    if (-not $hard -and $s.needsRestart) { $soft = [string]$s.needsRestart }
    if (-not $hard -and -not $soft) {
        $disk = Get-DiskCliVersion
        if ($disk -and $s.cliVersion -and (Compare-Ver $disk ([string]$s.cliVersion) 3) -gt 0) { $soft = "CLI 已更新到 $disk（執行中 $($s.cliVersion)）" }
    }

    # 啟動後驗證與定期端對端測試
    if (-not $hard -and $nConn -gt 0 -and $age -ge 20) {
        $periodic = ([int]$cfgR.E2E.EveryMin -gt 0) -and (($now - [int64]$s.e2eAt) -ge [int]$cfgR.E2E.EveryMin * 60)
        if ($s.verifyPending -or $Script:ForceProbe -or $periodic) {
            $idleOk = $true
            if (-not $s.verifyPending -and -not $Script:ForceProbe) { $idleOk = (Get-NewestJsonlAgeSec $Srv.Dir) -ge [int]$cfgR.IdleSec }
            if ($idleOk) {
                $e = Invoke-RcE2E -Srv $Srv -Cli $Cli
                if ($e.ok -eq $true) { $s.verifyPending = $false; $s.e2eTries = 0; $s.e2eOkAt = $now }
                elseif ($null -eq $e.ok -and $e.why -eq '還沒取得會話 ID' -and $age -lt [int]$cfgR.StartupWaitSec) {
                    $res.Healthy = $false     # 會話網址可能還沒印出來，稍候再試
                    $res.WaitSec = 15
                }
                elseif ($null -eq $e.ok) { $s.verifyPending = $false }   # 不支援或沒有會話 ID：改以 P1–P3 為準
                else {
                    $s.e2eTries = [int]$s.e2eTries + 1
                    if ($s.e2eTries -ge 2) { $hard = "端對端測試連續失敗（$($e.why)）"; $s.e2eTries = 0 }
                    else { $res.Healthy = $false; $res.WaitSec = 60 }
                }
            }
        }
    }
    elseif ($s.verifyPending -and $age -lt [int]$cfgR.StartupWaitSec) {
        $res.Healthy = $false
        $res.WaitSec = 15
    }
    if (-not $hard -and $noConnPending) {
        # 再觀察一次（30 秒內）再下結論
        $res.Healthy = $false
        if ($res.WaitSec -le 0 -or $res.WaitSec -gt 30) { $res.WaitSec = 30 }
    }

    if ($hard) {
        $s.status = 'DOWN'
        $s.summary = $hard
        if (Restart-RcServer -Srv $Srv -Why $hard) { $res.Healthy = $false; $res.WaitSec = 30 }
        return $res
    }
    if ($soft) {
        if (-not $s.softSince) { $s.softSince = $now }
        $s.status = 'DEGRADED'
        $s.summary = $soft
        $idle = (Get-NewestJsonlAgeSec $Srv.Dir) -ge [int]$cfgR.IdleSec
        if ($idle -or ($now - [int64]$s.softSince) -ge [int]$cfgR.SoftMaxWaitMin * 60) {
            if (Restart-RcServer -Srv $Srv -Why $soft) { $res.Healthy = $false; $res.WaitSec = 30 }
        }
        return $res
    }
    if ($s.problem) { $s.status = 'NEEDS-USER'; $s.summary = [string]$s.problem.hint; return $res }
    if ($noConnPending) { $s.status = 'VERIFYING'; $s.summary = '暫時看不到對外連線，30 秒內再確認' }
    elseif ($res.Healthy -eq $false) { $s.status = 'VERIFYING'; $s.summary = '啟動後驗證中' }
    else { $s.status = 'UP'; $s.summary = '正常' }
    return $res
}

function Step-Rc {
    param([hashtable]$Snap, [string]$Reason)
    $res = @{ Healthy = $true; WaitSec = 0 }
    if (-not $Script:Cfg.Rc.Enabled) { return $res }
    $cli = Get-Cli
    foreach ($srv in (Get-RcServers)) {
        try { $r = Step-RcServer -Srv $srv -Snap $Snap -Cli $cli -Reason $Reason }
        catch {
            Write-GuardLog -Level ERROR -Msg "檢查 RC $($srv.Name) 時發生錯誤：$($_.Exception.Message)`n$($_.ScriptStackTrace)"
            $r = @{ Healthy = $false; WaitSec = 60 }
        }
        $ds = Get-Val $Script:State.rc $srv.Name @{}
        Write-GuardDebug "RC $($srv.Name)：健康=$($r.Healthy) 等待=$($r.WaitSec) 狀態=$(Format-Val $ds.status) pid=$(Format-Val $ds.pid) 連線=$(Format-Val $ds.connCount) 啟動方式=$(Format-Val $ds.launchModeNow) $([string]$ds.summary)"
        if (-not $r.Healthy) {
            $res.Healthy = $false
            if ($res.WaitSec -le 0 -or ($r.WaitSec -gt 0 -and $r.WaitSec -lt $res.WaitSec)) { $res.WaitSec = $r.WaitSec }
        }
    }
    # 清掉已不在設定中的伺服器紀錄
    $names = @(Get-RcServers | ForEach-Object { $_.Name })
    foreach ($k in @($Script:State.rc.Keys)) { if ($names -notcontains $k) { $Script:State.rc.Remove($k) } }
    return $res
}

function New-RcProject {
    param([string]$Name)
    if (-not (Test-ValidName $Name)) { return "專案名稱不合法：$Name（只能用小寫英數、-、_，最多 40 字）" }
    $current = @(Get-RcServers)
    if (@($current | Where-Object { $_.Name -eq $Name }).Count -gt 0) { return (Start-RcServer -Name $Name) }
    $dyn = Read-JsonFile $Script:P.Projects
    if (-not ($dyn -is [hashtable])) { $dyn = @{ projects = @() } }
    $projects = @($dyn.projects | Where-Object { $_ -is [hashtable] })
    if ($projects.Count -ge [int]$Script:Cfg.Rc.MaxProjects) { return "已達專案上限 $($Script:Cfg.Rc.MaxProjects)（guard.json 的 Rc.MaxProjects）" }
    $dir = Join-Path ([string]$Script:Cfg.Rc.ProjectsRoot) $Name
    if (Test-DryRun "建立專案 $dir 並啟動 RC") { return 'dryrun' }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if ($Script:Cfg.Rc.NewProjGitInit -and -not (Test-Path -LiteralPath (Join-Path $dir '.git'))) {
        $git = Get-Command git.exe -ErrorAction SilentlyContinue
        if ($git) { [void](Invoke-Exe -File $git.Path -Arguments @('init', '-q') -WorkDir $dir -TimeoutSec 60) }
    }
    $projects += , @{ Name = $Name; Dir = $dir; Title = "$env:COMPUTERNAME $Name"; createdAt = (Get-UnixNow) }
    $dyn.projects = $projects
    Write-JsonFile -Path $Script:P.Projects -Obj $dyn
    $r = Start-RcServer -Name $Name
    return "已建立 $dir；$r（數十秒後在 claude.ai/code 的會話清單出現「$env:COMPUTERNAME $Name」）"
}

function Remove-RcProject {
    param([string]$Name)
    $dyn = Read-JsonFile $Script:P.Projects
    if (-not ($dyn -is [hashtable])) { return "找不到動態專案 $Name" }
    $projects = @($dyn.projects | Where-Object { $_ -is [hashtable] })
    $hit = @($projects | Where-Object { ([string]$_.Name).ToLowerInvariant() -eq $Name })
    if ($hit.Count -eq 0) { return "找不到動態專案 $Name（設定檔中的伺服器請用 rc-off）" }
    [void](Stop-RcServer -Name $Name)
    $srv = @{ Name = $Name }
    $p = Get-RcPaths $srv
    if (-not (Test-DryRun "移除排程工作 $($p.Task)")) {
        Unregister-ScheduledTask -TaskName $p.Task -Confirm:$false -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $p.Stop, $p.Spec, $p.Kick -Force -ErrorAction SilentlyContinue
    }
    $dyn.projects = @($projects | Where-Object { ([string]$_.Name).ToLowerInvariant() -ne $Name })
    Write-JsonFile -Path $Script:P.Projects -Obj $dyn
    return "已停止並移除 RC 專案 $Name（資料夾保留：$($hit[0].Dir)）"
}

#endregion

#region ── 狀態檔、診斷 ─────────────────────────────────────────────────────

function Get-OverallStatus {
    if ($Script:State.guard.paused) { return 'PAUSED' }
    $d = $Script:State.desktop
    if ($Script:Cfg.Desktop.Enabled -and -not $d.userOff -and [string]$d.phase -in @('verify', 'repair', 'updatewait')) { return 'REPAIRING' }
    $worst = 'OK'
    foreach ($srv in (Get-RcServers)) {
        $st = [string](Get-Val (Get-Val $Script:State.rc $srv.Name @{}) 'status' '')
        if ($st -in @('DOWN', 'BACKOFF', 'STARTING', 'VERIFYING')) { return 'REPAIRING' }
        if ($st -in @('NEEDS-USER', 'DEGRADED')) { $worst = 'ATTENTION' }
    }
    if ($Script:ConfigProblems.Count -gt 0) { $worst = 'ATTENTION' }
    return $worst
}

function Get-StatusText {
    $L = New-Object System.Collections.Generic.List[string]
    $now = Get-UnixNow
    $overall = Get-OverallStatus
    $L.Add("ClaudeGuard $Script:GuardVersion　主機 $env:COMPUTERNAME　更新於 $(Format-Ts $now 'yyyy-MM-dd HH:mm:ss')")
    $L.Add("整體：$overall　（模式 $Script:Mode）")
    if ($Script:DryRunEffective) { $L.Add('※ DryRun：只記錄、不動作') }
    foreach ($cp in @($Script:ConfigProblems)) { $L.Add("※ $cp") }
    $L.Add('')
    $d = $Script:State.desktop
    $lt = Get-Val $d 'latest' @{}
    $verLine = "執行中 $(Format-Val $d.runningVersion)／已安裝 $(Format-Val $d.installedVersion)／最新 $(Format-Val $lt.version)"
    $L.Add("[Desktop] $(Format-Val $d.summary)")
    $L.Add("  版本：$verLine")
    if ([string]$d.phase -ne 'normal' -and $d.phase) { $L.Add("  階段：$($d.phase)　上一步：$($d.lastAction)（$(Format-Age $d.lastActionAt)）") }
    if ($d.updateTarget) { $L.Add("  更新目標：$($d.updateTarget)") }
    $L.Add('')
    $cli = $Script:State.cli
    $cliPath = '未找到'
    if ($cli.path) { $cliPath = [string]$cli.path }
    $L.Add("[Claude Code CLI] $cliPath　版本 $(Format-Val $cli.version)")
    foreach ($srv in (Get-RcServers)) {
        $s = Get-Val $Script:State.rc $srv.Name @{}
        $L.Add("[RC $($srv.Name)] $(Format-Val $s.status)　$([string]$s.summary)")
        $L.Add("  資料夾：$($srv.Dir)　會話名稱：$($srv.Title)")
        if ($s.sessionId) { $L.Add("  網址：https://claude.ai/code/$($s.sessionId)") }
        $dbgText = '-'
        if ($null -ne $s.debugAge -and [int]$s.debugAge -lt 999999) { $dbgText = "$([int]([int]$s.debugAge / 60)) 分鐘前" }
        if ($s.debugSilent) { $dbgText += '（本次啟動後未寫入）' }
        $L.Add("  pid $(Get-Val $s 'pid' '-')（$(Format-Age $s.startedAt) 啟動）　連線 $(Get-Val $s 'connCount' '-')　日誌 $dbgText　啟動方式 $(Format-Val $s.launchModeNow)")
        $e = Get-Val $s 'e2e' $null
        if ($e) {
            $okText = '略過'
            if ($e.ok -eq $true) { $okText = 'OK' } elseif ($e.ok -eq $false) { $okText = '失敗' }
            $L.Add("  端對端：$okText　$($e.why)（$(Format-Age $e.at)）")
        }
        if ($s.problem) { $L.Add("  需要你處理：$($s.problem.hint)"); if ($s.problem.line) { $L.Add("    訊息：$($s.problem.line)") } }
        if ($s.lastRestartAt) { $L.Add("  上次重啟：$(Format-Age $s.lastRestartAt)（$($s.lastRestartWhy)）") }
    }
    $L.Add('')
    $lc = $Script:State.lastCommand
    if ($lc -and $lc.cmd) { $L.Add("最近指令：$($lc.cmd)（$(Format-Age $lc.at)）→ $($lc.result)") }
    $ck = $null
    try { $ck = Read-JsonFile (Join-Path $Script:P.Logs 'check.json') } catch { $ck = $null }
    if ($ck -is [hashtable] -and $ck.at -and $ck.counts -is [hashtable]) {
        $L.Add("最近檢查：$(Format-Age $ck.at)　通過 $($ck.counts.PASS)／注意 $($ck.counts.WARN)／失敗 $($ck.counts.FAIL)　（完整報告 check.txt）")
    }
    if (Test-DebugActive) { $L.Add("DEBUG 記錄：開啟中，到 $(Format-Ts $Script:State.guard.debugUntil 'HH:mm') 自動關閉") }
    $L.Add('最近事件：')
    foreach ($ev in @(Get-Val $Script:State 'events' @()) | Select-Object -Last 10) { $L.Add("  $(Format-Ts $ev.at)  $($ev.msg)") }
    $L.Add('')
    $L.Add('指令：在 inbox 建立同名檔案或資料夾 → status / probe / restart / restart-rc / restart-desktop / force / update / cliupdate / deep / pause / resume / desktop-off / desktop-on / rc-off-名稱 / rc-on-名稱 / newproj-名稱 / stopproj-名稱 / diag / check / debug / debug-on / debug-off')
    return ($L -join "`r`n")
}

function Write-Status {
    try {
        $text = Get-StatusText
        Write-TextAtomic -Path (Join-Path $Script:P.Logs 'status.txt') -Text $text -Bom
        if ($Script:P.SyncHost) {
            try { Write-TextAtomic -Path (Join-Path $Script:P.SyncHost 'status.txt') -Text $text -Bom }
            catch { Write-GuardLog -Level WARN -Msg "寫入同步資料夾狀態檔失敗：$($_.Exception.Message)" }
        }
    }
    catch { Write-GuardLog -Level ERROR -Msg "產生狀態檔失敗：$($_.Exception.Message)" }
}

function Get-DiagText {
    param([switch]$WithDoctor)
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add("ClaudeGuard 診斷 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')　$env:COMPUTERNAME　$([Environment]::OSVersion.VersionString)　PS $($PSVersionTable.PSVersion)")
    $snap = Get-ProcSnapshot
    $f = Get-DesktopFacts $snap
    $L.Add("`r`n== Desktop ==")
    $L.Add(($f.Inst | ConvertTo-Json -Depth 4))
    $L.Add("執行中：$($f.Running)　pid $(if ($f.Main) { $f.Main.Pid })　版本 $($f.RunningVersion)　回應 $($f.Responding)　更新程式 $($f.Updater)")
    $L.Add('程序：' + ((@($f.Pids) | ForEach-Object { $x = $snap[[int]$_]; if ($x) { "$($x.Pid):$($x.Name)" } }) -join ' '))
    $lt = Get-LatestDesktop -Force
    $L.Add("最新版：$($lt.version)　$($lt.url)")
    foreach ($n in @($Script:Cfg.Desktop.Services)) { $sv = Get-Service -Name $n -ErrorAction SilentlyContinue; $L.Add("服務 ${n}：$(if ($sv) { $sv.Status } else { '不存在' })") }
    $L.Add('待重開機：' + (@(Get-PendingReboot) -join ', '))
    $L.Add("磁碟剩餘：$(Get-FreeGB $env:LOCALAPPDATA) GB")
    $L.Add("`r`n== Desktop main.log（尾端）==")
    $L.Add((Get-FileTail -Path (Get-DesktopLogPath $f.Inst) -Lines 40))
    $cli = Get-Cli -Refresh
    $L.Add("`r`n== Claude Code CLI ==")
    $L.Add("路徑：$cli（$($Script:State.cli.kind)）　版本：$(Get-DiskCliVersion -Force)")
    if ($cli) {
        $a = Get-AuthStatus $cli
        $L.Add("登入：ok=$($a.ok) method=$($a.method)")
        if ($WithDoctor) {
            $doc = Invoke-Exe -File $cli -Arguments @('doctor') -TimeoutSec 90 -CleanEnv
            $L.Add('claude doctor：')
            $L.Add(($doc.Out + "`r`n" + $doc.Err).Trim())
        }
    }
    $L.Add("`r`n== 排程工作 ==")
    foreach ($t in @(Get-ScheduledTask -TaskName 'ClaudeGuard-*' -ErrorAction SilentlyContinue)) {
        $info = Get-ScheduledTaskInfo -TaskName $t.TaskName -ErrorAction SilentlyContinue
        $L.Add("$($t.TaskName)：$($t.State)　上次 $($info.LastRunTime) 結果 $($info.LastTaskResult)")
    }
    foreach ($srv in (Get-RcServers)) {
        $p = Get-RcPaths $srv
        $L.Add("`r`n== RC $($srv.Name)（$($srv.Dir)）==")
        $L.Add('runfile：' + (((Read-RunFile $p.Run).GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '))
        $L.Add('-- 輸出（尾端）--')
        $L.Add((Get-FileTail -Path $p.Out -Lines 30))
        $L.Add('-- debug（尾端）--')
        $L.Add((Get-FileTail -Path $p.Debug -Lines 30))
    }
    $L.Add("`r`n== guard.log（尾端）==")
    $L.Add((Get-FileTail -Path $Script:LogFile -Lines 60))
    return ($L -join "`r`n")
}

function Invoke-Diag {
    $text = Get-DiagText -WithDoctor
    $path = Join-Path $Script:P.Logs ('diag-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
    Write-TextAtomic -Path $path -Text $text -Bom
    Get-ChildItem -LiteralPath $Script:P.Logs -Filter 'diag-*.txt' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -Skip 10 | Remove-Item -Force -ErrorAction SilentlyContinue
    return $path
}

#endregion

#region ── 安裝輔助（Setup 模式）──────────────────────────────────────────

function New-EventTrigger {
    param([string]$Subscription, [string]$Delay)
    $cls = Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskEventTrigger'
    $t = New-CimInstance -CimClass $cls -ClientOnly
    $t.Enabled = $true
    $t.Subscription = $Subscription
    $t.Delay = $Delay
    return $t
}

function New-SessionTrigger {
    param([int]$StateChange, [string]$Delay)
    $cls = Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskSessionStateChangeTrigger'
    $t = New-CimInstance -CimClass $cls -ClientOnly
    $t.Enabled = $true
    $t.StateChange = $StateChange
    $t.Delay = $Delay
    $t.UserId = (Get-TaskUser)
    return $t
}

function Get-PowerShellExe {
    return (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe')
}

function Get-GuardInvokeArgs {
    param([string]$GuardMode, [int]$TimeoutSec = 7200)
    return @('run', '--wait', '--timeout', [string]$TimeoutSec, '--', (Get-PowerShellExe), '-NoProfile', '-NonInteractive',
        '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Script:P.Home 'guard.ps1'), '-Mode', $GuardMode)
}

function Register-GuardTasks {
    $user = Get-TaskUser
    $prin = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $helper = $Script:P.Helper
    $wd = $Script:P.Home
    $failed = 0
    $register = {
        param([string]$Name, [string]$Desc, $Action, $Trigger, $Settings)
        try {
            Register-ScheduledTask -TaskName $Name -TaskPath '\' -Action $Action -Trigger $Trigger -Principal $prin -Settings $Settings -Description $Desc -Force | Out-Null
            Write-Host "  已註冊 $Name"
            return $true
        }
        catch {
            Write-Host "  註冊 $Name 失敗：$($_.Exception.Message)" -ForegroundColor Yellow
            Write-GuardLog -Level ERROR -Msg "註冊 $Name 失敗：$($_.Exception.Message)"
            return $false
        }
    }

    # 重複間隔一律明確給「重複期間」（約 10 年）：不同 Windows 版本對「省略 = 無限期」的處理不一致
    $forever = New-TimeSpan -Days 3650
    # 巡檢：每 20 分鐘
    $t1 = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) -RepetitionInterval (New-TimeSpan -Minutes 20) -RepetitionDuration $forever
    $a1 = New-ScheduledTaskAction -Execute $helper -Argument (ConvertTo-ArgString (Get-GuardInvokeArgs 'Patrol')) -WorkingDirectory $wd
    if (-not (& $register 'ClaudeGuard-Patrol' 'ClaudeGuard：每 20 分鐘巡檢 Desktop 與 RC' $a1 $t1 (New-GuardSettings -Limit (New-TimeSpan -Hours 2)))) { $failed++ }

    # 事件：登入、解鎖、遠端/本機連線、睡眠喚醒（事件觸發器建立失敗時至少保留登入觸發）
    $logon = New-ScheduledTaskTrigger -AtLogOn -User $user
    $logon.Delay = 'PT1M'
    $trigs = @($logon)
    try {
        $wakeXml = "<QueryList><Query Id=`"0`" Path=`"System`"><Select Path=`"System`">*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and (EventID=1)]]</Select><Select Path=`"System`">*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and (EventID=507)]]</Select></Query></QueryList>"
        $trigs += @((New-SessionTrigger -StateChange 8 -Delay 'PT30S'), (New-SessionTrigger -StateChange 3 -Delay 'PT30S'),
            (New-SessionTrigger -StateChange 1 -Delay 'PT30S'), (New-EventTrigger -Subscription $wakeXml -Delay 'PT2M'))
    }
    catch { Write-Host "  解鎖/喚醒觸發器建立失敗，只保留登入觸發：$($_.Exception.Message)" -ForegroundColor Yellow }
    $a2 = New-ScheduledTaskAction -Execute $helper -Argument (ConvertTo-ArgString (Get-GuardInvokeArgs 'Event')) -WorkingDirectory $wd
    if (-not (& $register 'ClaudeGuard-Event' 'ClaudeGuard：開機登入、解鎖、喚醒後確認 Claude' $a2 $trigs (New-GuardSettings -Limit (New-TimeSpan -Hours 2)))) {
        # 事件／解鎖觸發器可能因權限被拒：退回只用登入觸發，喚醒後由每 20 分鐘的巡檢接手
        if ($trigs.Count -gt 1 -and (& $register 'ClaudeGuard-Event' 'ClaudeGuard：登入後確認 Claude' $a2 @($logon) (New-GuardSettings -Limit (New-TimeSpan -Hours 2)))) {
            Write-Host '  ClaudeGuard-Event 只保留登入觸發（解鎖、喚醒觸發器無法建立）' -ForegroundColor Yellow
            Write-GuardLog -Level WARN -Msg 'ClaudeGuard-Event 改用登入觸發'
        }
        else { $failed++ }
    }

    # 當機：claude.exe 應用程式錯誤 / 無回應
    try {
        $crashXml = "<QueryList><Query Id=`"0`" Path=`"Application`"><Select Path=`"Application`">*[System[Provider[@Name='Application Error' or @Name='Application Hang'] and (EventID=1000 or EventID=1002)]] and *[EventData[Data='claude.exe']]</Select></Query></QueryList>"
        $a3 = New-ScheduledTaskAction -Execute $helper -Argument (ConvertTo-ArgString (Get-GuardInvokeArgs 'Crash')) -WorkingDirectory $wd
        if (-not (& $register 'ClaudeGuard-Crash' 'ClaudeGuard：claude.exe 當機時立即檢查' $a3 (New-EventTrigger -Subscription $crashXml -Delay 'PT30S') (New-GuardSettings -Limit (New-TimeSpan -Hours 2)))) { $failed++ }
    }
    catch { Write-Host "  當機觸發器建立失敗（巡檢仍會在 20 分鐘內發現）：$($_.Exception.Message)" -ForegroundColor Yellow }

    # 閘門：每分鐘看 inbox；空的就立刻結束，不啟動 PowerShell
    $gateArgs = @('gate', '--dir', $Script:P.Inbox, '--timeout', '1800', '--', (Get-PowerShellExe), '-NoProfile', '-NonInteractive',
        '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Script:P.Home 'guard.ps1'), '-Mode', 'Cmd')
    $t4 = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) -RepetitionInterval (New-TimeSpan -Minutes 1) -RepetitionDuration $forever
    $a4 = New-ScheduledTaskAction -Execute $helper -Argument (ConvertTo-ArgString $gateArgs) -WorkingDirectory $wd
    if (-not (& $register 'ClaudeGuard-Gate' 'ClaudeGuard：遠端指令閘門（inbox）' $a4 $t4 (New-GuardSettings -Limit (New-TimeSpan -Minutes 40)))) { $failed++ }

    $cli = Get-Cli -Refresh
    foreach ($srv in (Get-RcServers)) {
        try {
            if ($cli) { [void](Write-RcSpec -Srv $srv -Cli $cli) }
            Register-RcTask -Srv $srv
            Write-Host "  已註冊 ClaudeGuard-RC-$($srv.Name)"
        }
        catch { $failed++; Write-Host "  註冊 RC $($srv.Name) 失敗：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
    Write-GuardLog -Level ACT -Msg "排程工作註冊完成（失敗 $failed 項）"
    return $failed
}

function Start-GuardNow {
    foreach ($srv in (Get-RcServers)) {
        if (-not $srv.Enabled) { continue }
        $p = Get-RcPaths $srv
        if (-not (Get-Val (Get-Val $Script:State.rc $srv.Name @{}) 'off' $false)) {
            Wait-RcLaunchGap     # 多台同時啟動會同時寫 ~/.claude.json：錯開
            Remove-Item -LiteralPath $p.Stop -Force -ErrorAction SilentlyContinue
            try { Start-RcTask -Srv $srv } catch { Write-GuardLog -Level ERROR -Msg "啟動 RC $($srv.Name) 失敗：$($_.Exception.Message)" }
        }
    }
    Start-ScheduledTask -TaskName 'ClaudeGuard-Patrol' -ErrorAction SilentlyContinue
}

#endregion

#region ── 檢查（Check）：逐項檢查，全部唯讀 ───────────────────────────────────

# 檢查項目：@{ Group; Name; Level = PASS|WARN|FAIL|SKIP|INFO; Detail; Hint; FixId; Target }
#   FixId：-Fix 時可自動處理的類型（見 Invoke-CheckFix）；Target：針對哪台 RC 伺服器
function New-CheckItem {
    param(
        [string]$Group, [string]$Name,
        [ValidateSet('PASS', 'WARN', 'FAIL', 'SKIP', 'INFO')][string]$Level,
        [string]$Detail = '', [string]$Hint = '', [string]$FixId = '', [string]$Target = ''
    )
    return @{ Group = $Group; Name = $Name; Level = $Level; Detail = $Detail; Hint = $Hint; FixId = $FixId; Target = $Target }
}

# 讀（唯讀）Claude 設定檔中與 Remote Control 有關的項目：env 區塊的變數名稱、apiKeyHelper、disableRemoteControl…
function Get-ClaudeSettingsFacts {
    param([string]$Path)
    $f = @{ Path = $Path; Exists = $false; Valid = $false; EnvNames = @(); EnvBaseUrl = ''; ApiKeyHelper = $false; DisableRc = $false; DisableBypass = $false; Error = '' }
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $f }
    $f.Exists = $true
    try {
        $t = Read-TextShared $Path 2
        if ($null -eq $t -or [string]::IsNullOrWhiteSpace($t.Text)) { $f.Error = '空檔案'; return $f }
        $j = ConvertFrom-Json -InputObject $t.Text -ErrorAction Stop
        if ($j -isnot [System.Management.Automation.PSCustomObject]) { $f.Error = '根不是物件'; return $f }
        $f.Valid = $true
        $names = @($j.PSObject.Properties | ForEach-Object { $_.Name })
        if (($names -contains 'env') -and $j.env -is [System.Management.Automation.PSCustomObject]) {
            $f.EnvNames = @($j.env.PSObject.Properties | ForEach-Object { $_.Name })
            if ($f.EnvNames -contains 'ANTHROPIC_BASE_URL') { $f.EnvBaseUrl = [string]$j.env.ANTHROPIC_BASE_URL }
        }
        if (($names -contains 'apiKeyHelper') -and -not [string]::IsNullOrWhiteSpace([string]$j.apiKeyHelper)) { $f.ApiKeyHelper = $true }
        if (($names -contains 'disableRemoteControl') -and $j.disableRemoteControl -eq $true) { $f.DisableRc = $true }
        if (($names -contains 'permissions') -and $j.permissions -is [System.Management.Automation.PSCustomObject]) {
            $pn = @($j.permissions.PSObject.Properties | ForEach-Object { $_.Name })
            if ($pn -contains 'disableBypassPermissionsMode') { $f.DisableBypass = $true }
        }
    }
    catch { $f.Error = $_.Exception.Message }
    return $f
}

function Get-RcEffectivePermMode {
    param([hashtable]$Srv)
    $m = [string]$Srv.PermissionMode
    if (-not $m) { $m = [string]$Script:Cfg.Rc.DefaultPermissionMode }
    return $m
}

# RC 伺服器輸出裡「需要人處理」的代碼 → 可自動處理的類型
function Get-FixIdForProblem {
    param([string]$Code)
    switch ($Code) {
        'trust' { return 'firstrun' }
        'consent' { return 'firstrun' }
        'prompt' { return 'firstrun' }
        'login' { return 'login' }
        'account' { return 'relogin' }
        'bypass' { return 'bypass' }
        'cli' { return 'cli' }
        'helper' { return 'helper' }
        default { return '' }
    }
}

function Format-TaskResult {
    param($Code)
    $u = [int64]0
    try { $u = [int64]$Code } catch { return [string]$Code }
    if ($u -lt 0) { $u += 4294967296 }
    switch ($u) {
        0 { return '成功' }
        267008 { return '就緒' }
        267009 { return '執行中' }
        267010 { return '已停用' }
        267011 { return '尚未執行過' }
        267014 { return '被停止' }
        default { return ('0x{0:X8}' -f $u) }
    }
}

# 插電時「睡眠」的等待秒數（0 = 從不睡眠）；讀不到回傳 $null。powercfg 輸出最後兩個 0x 開頭的數字依序是 AC、DC（各語系相同）
function Get-SleepTimeouts {
    try {
        $r = Invoke-Exe -File (Join-Path $env:WINDIR 'System32\powercfg.exe') -Arguments @('/query', 'SCHEME_CURRENT', 'SUB_SLEEP', 'STANDBYIDLE') -TimeoutSec 20
        $hex = @([regex]::Matches([string]$r.Out, '0x[0-9a-fA-F]{8}') | ForEach-Object { $_.Value })
        if ($hex.Count -lt 2) { return $null }
        return @{
            AcSec = [Convert]::ToInt64($hex[$hex.Count - 2].Substring(2), 16)
            DcSec = [Convert]::ToInt64($hex[$hex.Count - 1].Substring(2), 16)
        }
    }
    catch { return $null }
}

function Format-SleepSec {
    param([int64]$Sec)
    if ($Sec -le 0) { return '從不' }
    if ($Sec -lt 60) { return "$Sec 秒" }
    return ('{0} 分鐘' -f [Math]::Ceiling($Sec / 60))
}

# 有電池（筆電、或接 UPS）就視為筆電；判斷不了也當作筆電（較保守：不替使用者改電源設定）
function Test-HasBattery {
    try { return (@(Get-CimInstance -ClassName Win32_Battery -ErrorAction Stop).Count -gt 0) }
    catch { return $true }
}

function Get-AutoLogonInfo {
    try {
        $k = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -ErrorAction Stop
        return @{ Enabled = ([string]$k.AutoAdminLogon -eq '1'); User = [string]$k.DefaultUserName }
    }
    catch { return @{ Enabled = $false; User = '' } }
}

# ── 各組檢查：回傳項目陣列（呼叫端用 @() 收集）──────────────────────────

function Get-CheckInstall {
    $g = '安裝'
    $items = New-Object System.Collections.Generic.List[hashtable]
    $psv = $PSVersionTable.PSVersion
    if ($PSVersionTable.PSEdition -eq 'Core' -or $psv.Major -ne 5) { [void]$items.Add((New-CheckItem $g 'PowerShell' 'INFO' "PowerShell $psv（排程工作固定用 Windows PowerShell 5.1 執行）")) }
    else { [void]$items.Add((New-CheckItem $g 'PowerShell' 'PASS' "Windows PowerShell $psv")) }
    $lm = [string]$ExecutionContext.SessionState.LanguageMode
    if ($lm -ne 'FullLanguage') {
        [void]$items.Add((New-CheckItem $g '語言模式' 'FAIL' $lm '受限語言模式下腳本無法正常運作（通常是 AppLocker／WDAC 原則）：請 IT 管理員放行 %LOCALAPPDATA%\ClaudeGuard'))
    }
    $homeDir = [string]$Script:P.Home
    if (Test-Path -LiteralPath (Join-Path $homeDir 'guard.ps1')) { [void]$items.Add((New-CheckItem $g 'ClaudeGuard' 'PASS' "v$Script:GuardVersion　$homeDir")) }
    else { [void]$items.Add((New-CheckItem $g 'ClaudeGuard' 'FAIL' "找不到 $homeDir\guard.ps1" '尚未安裝：執行 Install-ClaudeGuard.cmd')) }
    $here = ''
    try { $here = Split-Path -Parent ([string]$PSCommandPath) } catch { $here = '' }
    if ($here -and ([IO.Path]::GetFullPath($here).TrimEnd('\', '/') -ine [IO.Path]::GetFullPath($homeDir).TrimEnd('\', '/'))) {
        [void]$items.Add((New-CheckItem $g '執行位置' 'INFO' "目前執行的是 $here 的 guard.ps1，不是已安裝的那份"))
    }
    $hp = [string]$Script:P.Helper
    if (-not (Test-Path -LiteralPath $hp)) {
        [void]$items.Add((New-CheckItem $g 'hiddenrun.exe' 'FAIL' '不存在' '重新執行 Install-ClaudeGuard.cmd（會重新編譯）；若被防毒隔離，到「Windows 安全性 → 保護歷程記錄」還原，並把 ClaudeGuard 資料夾加入排除項目' 'helper'))
    }
    else {
        $code = Invoke-Helper -Arguments @('selftest') -TimeoutSec 30
        if ($code -eq 0) { [void]$items.Add((New-CheckItem $g 'hiddenrun.exe' 'PASS' '自我測試通過')) }
        elseif ($code -eq -2) {
            [void]$items.Add((New-CheckItem $g 'hiddenrun.exe' 'FAIL' "無法執行：$Script:HelperError" '多半是被防毒軟體隔離：到「Windows 安全性 → 保護歷程記錄」還原，把 ClaudeGuard 資料夾加入排除項目後重新安裝' 'helper'))
        }
        else { [void]$items.Add((New-CheckItem $g 'hiddenrun.exe' 'FAIL' "自我測試失敗（結束碼 $code）" '重新執行 Install-ClaudeGuard.cmd' 'helper')) }
    }
    if (Test-Path -LiteralPath $Script:P.Config) {
        if (@($Script:ConfigProblems).Count -gt 0) { [void]$items.Add((New-CheckItem $g 'guard.json' 'FAIL' (@($Script:ConfigProblems) -join '；') '修正 guard.json 的 JSON 格式（暫時使用預設值運作）')) }
        else { [void]$items.Add((New-CheckItem $g 'guard.json' 'PASS' $Script:P.Config)) }
    }
    else { [void]$items.Add((New-CheckItem $g 'guard.json' 'INFO' '不存在，使用預設值')) }
    $free = Get-FreeGB $homeDir
    if ($free -lt 0.5) { [void]$items.Add((New-CheckItem $g '磁碟空間' 'FAIL' "剩 $free GB" '清出空間，否則日誌與修復備份寫不進去')) }
    elseif ($free -lt 2) { [void]$items.Add((New-CheckItem $g '磁碟空間' 'WARN' "剩 $free GB" '空間偏低')) }
    else { [void]$items.Add((New-CheckItem $g '磁碟空間' 'PASS' "剩 $free GB")) }
    return $items.ToArray()
}

function Get-CheckConfig {
    $g = '設定'
    $items = New-Object System.Collections.Generic.List[hashtable]
    if ($Script:DryRunEffective) { [void]$items.Add((New-CheckItem $g 'DryRun' 'WARN' '只記錄、不動作' '把 guard.json 的 DryRun 改成 false')) }
    if ([bool]$Script:State.guard.paused) { [void]$items.Add((New-CheckItem $g '守護' 'WARN' '已暫停' '傳 resume 指令，或開始功能表「恢復守護」（Check -Fix 會詢問是否恢復）' 'resume')) }
    if (-not $Script:Cfg.Rc.Enabled) {
        [void]$items.Add((New-CheckItem $g 'Remote Control' 'SKIP' '已停用（guard.json 的 Rc.Enabled=false）'))
    }
    else {
        $servers = @(Get-RcServers)
        $cfgServers = @($Script:Cfg.Rc.Servers | Where-Object { $_ -is [hashtable] })
        $badNames = @($cfgServers | Where-Object { -not (Test-ValidName ([string]$_.Name).ToLowerInvariant()) })
        if ($badNames.Count -gt 0) { [void]$items.Add((New-CheckItem $g 'RC 伺服器名稱' 'WARN' "$($badNames.Count) 筆名稱不合法而被略過" '名稱只能用小寫英數、-、_，最多 40 字')) }
        if ($servers.Count -eq 0) { [void]$items.Add((New-CheckItem $g 'RC 伺服器' 'WARN' '沒有任何 RC 伺服器' '在 guard.json 的 Rc.Servers 加入至少一台')) }
        $homeFull = ''
        try { $homeFull = [IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\', '/') } catch { $homeFull = [string]$env:USERPROFILE }
        $seen = @{}
        foreach ($srv in $servers) {
            if (-not $srv.Enabled) { continue }
            $dir = [string]$srv.Dir
            $full = $dir
            try { $full = [IO.Path]::GetFullPath($dir).TrimEnd('\', '/') } catch { $full = $dir }
            $nm = "RC $($srv.Name) 資料夾"
            if ($full -ieq $homeFull) {
                [void]$items.Add((New-CheckItem $g $nm 'FAIL' "$dir 是使用者主目錄" 'Claude 不會把主目錄存成「已信任」，每次都會卡在信任提問：改用子資料夾（例如 ClaudeProjects）'))
            }
            elseif ($seen.ContainsKey($full.ToLowerInvariant())) {
                [void]$items.Add((New-CheckItem $g $nm 'FAIL' "與 RC $($seen[$full.ToLowerInvariant()]) 用同一個資料夾" '同資料夾只能有一個 RC 伺服器（官方限制）：各自使用不同資料夾'))
            }
            elseif (-not (Test-Path -LiteralPath $dir)) {
                [void]$items.Add((New-CheckItem $g $nm 'INFO' "$dir（尚未建立，啟動時自動建立）"))
            }
            else { [void]$items.Add((New-CheckItem $g $nm 'PASS' $dir)) }
            if (-not $seen.ContainsKey($full.ToLowerInvariant())) { $seen[$full.ToLowerInvariant()] = $srv.Name }
        }
    }
    $sd = [string]$Script:Cfg.SyncDir
    if (-not $sd) {
        [void]$items.Add((New-CheckItem $g '雲端同步資料夾' 'INFO' '未設定：手機不能遠端下指令或看狀態檔（RC 本身不受影響）'))
    }
    elseif (-not (Test-Path -LiteralPath $sd)) {
        [void]$items.Add((New-CheckItem $g '雲端同步資料夾' 'WARN' "$sd 不存在" '確認雲端同步程式（OneDrive／Dropbox…）已登入並啟動，或修改 guard.json 的 SyncDir'))
    }
    else {
        $syncHost = [string]$Script:P.SyncHost
        $probe = Join-Path $syncHost ('.cg-write-test-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        try {
            if (-not (Test-Path -LiteralPath $syncHost)) { New-Item -ItemType Directory -Path $syncHost -Force | Out-Null }
            [IO.File]::WriteAllText($probe, 'x')
            Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
            [void]$items.Add((New-CheckItem $g '雲端同步資料夾' 'PASS' "可寫入 $syncHost"))
        }
        catch { [void]$items.Add((New-CheckItem $g '雲端同步資料夾' 'WARN' "無法寫入 $syncHost：$($_.Exception.Message)" '檢查資料夾權限或雲端同步狀態')) }
    }
    if ([string]$Script:Cfg.Remote.Token) { [void]$items.Add((New-CheckItem $g '遠端指令 token' 'INFO' '已設定：手機指令檔名需加 @token，或檔案內容寫 token')) }
    return $items.ToArray()
}

function Get-CheckCli {
    $g = 'Claude Code CLI'
    $items = New-Object System.Collections.Generic.List[hashtable]
    if (-not $Script:Cfg.Rc.Enabled) { [void]$items.Add((New-CheckItem $g 'CLI' 'SKIP' 'Remote Control 已停用')); return $items.ToArray() }
    $cli = Get-Cli -Refresh
    if (-not $cli) {
        [void]$items.Add((New-CheckItem $g 'CLI' 'FAIL' '找不到 claude 命令列工具' '安裝官方 CLI：irm https://claude.ai/install.ps1 | iex（Check -Fix 會代為安裝）' 'cli'))
        return $items.ToArray()
    }
    $ver = Get-CliVersion $cli
    if ($ver) { [void]$items.Add((New-CheckItem $g 'CLI' 'PASS' "版本 $ver　$cli")) }
    else { [void]$items.Add((New-CheckItem $g 'CLI' 'FAIL' "$cli 執行後沒有版本資訊" '執行 claude doctor 看原因；必要時重新安裝 CLI' 'cli')) }
    $a = Get-AuthStatus $cli
    if ($a.ok -eq $true) { [void]$items.Add((New-CheckItem $g '登入' 'PASS' "已用 $($a.method) 登入")) }
    elseif ($null -eq $a.ok) { [void]$items.Add((New-CheckItem $g '登入' 'SKIP' '這個版本沒有 auth status，改由 RC 輸出判斷')) }
    else {
        $why = $a.text
        if ($why.Length -gt 120) { $why = $why.Substring(0, 120) + '…' }
        [void]$items.Add((New-CheckItem $g '登入' 'FAIL' "未登入，或登入方式不是 claude.ai 訂閱（$($a.method)）$why" '執行 claude auth login 並選 claude.ai（RC 不支援 API 金鑰）' 'login'))
    }
    # 會讓 RC 無法使用的設定（env 區塊、apiKeyHelper、disableRemoteControl）。守護啟動 RC 時會從「環境變數」移除這些，但設定檔裡的無法繞過
    $block = @($Script:Cfg.Rc.UnsetEnv)
    $paths = New-Object System.Collections.Generic.List[string]
    [void]$paths.Add((Get-ClaudeSettingsPath))
    foreach ($srv in @(Get-RcServers)) {
        if (-not $srv.Enabled) { continue }
        $projClaude = Join-Path $srv.Dir '.claude'
        [void]$paths.Add((Join-Path $projClaude 'settings.json'))
        [void]$paths.Add((Join-Path $projClaude 'settings.local.json'))
    }
    $ms = Join-Path (Join-Path $env:ProgramFiles 'ClaudeCode') 'managed-settings.json'
    [void]$paths.Add($ms)
    $problems = New-Object System.Collections.Generic.List[string]
    $telemetry = New-Object System.Collections.Generic.List[string]
    foreach ($pth in @($paths | Select-Object -Unique)) {
        $f = Get-ClaudeSettingsFacts $pth
        if (-not $f.Exists -or -not $f.Valid) { continue }
        foreach ($n in $f.EnvNames) {
            if ($block -contains $n) {
                if ($n -eq 'ANTHROPIC_BASE_URL' -and $f.EnvBaseUrl -match '^https://api\.anthropic\.com/?$') { continue }
                [void]$problems.Add("$pth 的 env 設了 $n")
            }
            if ($n -in @('DISABLE_TELEMETRY', 'DO_NOT_TRACK')) { [void]$telemetry.Add($n) }
        }
        if ($f.ApiKeyHelper) { [void]$problems.Add("$pth 設了 apiKeyHelper") }
        if ($f.DisableRc) { [void]$problems.Add("$pth 的 disableRemoteControl 為 true") }
    }
    if ($problems.Count -gt 0) {
        [void]$items.Add((New-CheckItem $g '擋住 RC 的設定' 'FAIL' (@($problems) -join '；') '依官方說明移除這些設定，RC 才能使用（ClaudeGuard 不會替你改這些）'))
    }
    else { [void]$items.Add((New-CheckItem $g '擋住 RC 的設定' 'PASS' '設定檔的 env／apiKeyHelper／disableRemoteControl 沒有問題')) }
    if ($telemetry.Count -gt 0 -and $ver -and ((Compare-Ver $ver '2.1.283' 3) -lt 0)) {
        [void]$items.Add((New-CheckItem $g 'DISABLE_TELEMETRY／DO_NOT_TRACK' 'WARN' "設定檔 env 有 $(@($telemetry | Select-Object -Unique) -join '、')，CLI $ver 太舊" 'RC 在這些變數下需要 CLI 2.1.283 以上：執行 claude update'))
    }
    $reg = $null
    try { $reg = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\ClaudeCode' -Name Settings -ErrorAction Stop } catch { $reg = $null }
    if ((Test-Path -LiteralPath $ms) -or $reg) { [void]$items.Add((New-CheckItem $g '組織管理設定' 'INFO' '這台電腦有 Claude Code 管理設定（managed settings）；若 RC 被政策關閉，需由管理員處理')) }
    return $items.ToArray()
}

function Get-CheckClaudeFiles {
    $g = 'Claude 檔案（唯讀）'
    $items = New-Object System.Collections.Generic.List[hashtable]
    $targets = @(
        @{ Name = '~/.claude.json'; Path = (Join-Path $env:USERPROFILE '.claude.json'); Key = 'claude.json' },
        @{ Name = '~/.claude/settings.json'; Path = (Get-ClaudeSettingsPath); Key = 'settings.json' },
        @{ Name = 'Desktop 設定檔'; Path = (Get-DesktopConfigPath); Key = 'claude_desktop_config.json' }
    )
    foreach ($t in $targets) {
        $v = Test-JsonFileValid $t.Path
        if ($v.state -eq 'invalid') { Start-Sleep -Seconds 2; $v = Test-JsonFileValid $t.Path }   # Claude 可能正好在寫入，再讀一次才下結論
        $kb = [Math]::Round([double]$v.bytes / 1KB, 1)
        switch ($v.state) {
            'absent' { [void]$items.Add((New-CheckItem $g $t.Name 'INFO' '不存在（正常，Claude 需要時會自己建立）')) }
            'ok' {
                $bk = Save-ConfigLastGood -Path $t.Path -Name $t.Key
                $extra = ''
                if ($bk) { $extra = '；已留最近完好備份' }
                [void]$items.Add((New-CheckItem $g $t.Name 'PASS' "完整的 JSON（$kb KB，頂層 $($v.keys) 項）$extra"))
            }
            'invalid' {
                $lg = Join-Path (Get-ConfigBackupDir) ($t.Key + '.lastgood')
                $hint = '這個檔案不是 ClaudeGuard 動的（ClaudeGuard 只會在 settings.json 加一行，並驗證其餘內容逐字相同）。先關閉 Claude 再看；不要刪除，改名保留，Claude 會重新產生'
                if (Test-Path -LiteralPath $lg) { $hint += "。最近完好的備份：$lg" }
                if ($v.truncated) { [void]$items.Add((New-CheckItem $g $t.Name 'FAIL' "檔案不完整（$($v.detail)）" $hint)) }
                else { [void]$items.Add((New-CheckItem $g $t.Name 'WARN' "不是嚴格的 JSON（$($v.detail)）" '若 Claude 運作正常可忽略；官方設定檔不接受註解與尾端逗號')) }
            }
            default { [void]$items.Add((New-CheckItem $g $t.Name 'INFO' "無法判斷：$($v.detail)")) }
        }
    }
    # 免核准設定：RC 會話以 bypassPermissions 啟動時需要
    $need = @()
    if ($Script:Cfg.Rc.Enabled) { $need = @(Get-RcServers | Where-Object { $_.Enabled -and (Get-RcEffectivePermMode $_) -eq 'bypassPermissions' }) }
    if ($need.Count -eq 0) {
        [void]$items.Add((New-CheckItem $g '免核准設定' 'SKIP' '沒有伺服器使用 bypassPermissions'))
    }
    else {
        $b = Get-ClaudeSettingBool $Script:ClaudeBypassKey
        switch ($b) {
            'true' { [void]$items.Add((New-CheckItem $g '免核准設定' 'PASS' "$Script:ClaudeBypassKey = true")) }
            'invalid' { [void]$items.Add((New-CheckItem $g '免核准設定' 'FAIL' 'settings.json 無法解析，無法代為設定' '先修好 settings.json，或在 RC 會話改用 -PermissionMode default')) }
            'other' { [void]$items.Add((New-CheckItem $g '免核准設定' 'WARN' "$Script:ClaudeBypassKey 的值不是 true／false" '請手動確認 ~/.claude/settings.json')) }
            default { [void]$items.Add((New-CheckItem $g '免核准設定' 'WARN' "$Script:ClaudeBypassKey 尚未設為 true：RC 會忽略免核准模式，改成每個動作都要在手機核准" '允許後由 Check -Fix 代設（只在檔案開頭加一行並先備份），或自行編輯 ~/.claude/settings.json' 'bypass')) }
        }
        $f = Get-ClaudeSettingsFacts (Get-ClaudeSettingsPath)
        if ($f.DisableBypass) { [void]$items.Add((New-CheckItem $g 'permissions.disableBypassPermissionsMode' 'WARN' '設定檔禁用了免核准模式' '移除該設定，或改用其他權限模式')) }
    }
    return $items.ToArray()
}

function Get-CheckTasks {
    $g = '排程工作'
    $items = New-Object System.Collections.Generic.List[hashtable]
    $expect = New-Object System.Collections.ArrayList
    [void]$expect.Add(@{ Name = 'ClaudeGuard-Patrol'; Interval = 'PT20M'; Required = $true; Label = '巡檢（每 20 分鐘）'; Rc = $false; Server = '' })
    [void]$expect.Add(@{ Name = 'ClaudeGuard-Event'; Interval = ''; Required = $true; Label = '登入／解鎖／喚醒'; Rc = $false; Server = '' })
    [void]$expect.Add(@{ Name = 'ClaudeGuard-Gate'; Interval = 'PT1M'; Required = $true; Label = '遠端指令閘門（每分鐘）'; Rc = $false; Server = '' })
    [void]$expect.Add(@{ Name = 'ClaudeGuard-Crash'; Interval = ''; Required = $false; Label = '當機觸發'; Rc = $false; Server = '' })
    if ($Script:Cfg.Rc.Enabled) {
        foreach ($srv in @(Get-RcServers)) {
            if ($srv.Enabled) { [void]$expect.Add(@{ Name = (Get-RcPaths $srv).Task; Interval = ''; Required = $true; Label = "RC $($srv.Name) 伺服器"; Rc = $true; Server = [string]$srv.Name }) }
        }
    }
    foreach ($e in $expect) {
        $t = Get-ScheduledTask -TaskName $e.Name -ErrorAction SilentlyContinue
        if (-not $t) {
            if ($e.Required) { [void]$items.Add((New-CheckItem $g $e.Name 'FAIL' '不存在' '重新註冊排程（Check -Fix 會處理）' 'tasks' $e.Server)) }
            else { [void]$items.Add((New-CheckItem $g $e.Name 'INFO' '不存在（選用；沒有它時當機會在 20 分鐘內由巡檢發現）')) }
            continue
        }
        $state = [string]$t.State
        $isFail = $false
        $isWarn = $false
        $notes = New-Object System.Collections.Generic.List[string]
        if ($state -eq 'Disabled') { [void]$notes.Add('已停用'); $isFail = $true }
        $act = @($t.Actions)[0]
        if ($act) {
            $exe = [string]$act.Execute
            if ($exe -and -not (Test-Path -LiteralPath $exe)) { [void]$notes.Add("程式不存在：$exe"); $isFail = $true }
            elseif ($exe -and $exe -ine [string]$Script:P.Helper) { [void]$notes.Add("指向另一份安裝：$exe"); $isWarn = $true }
        }
        if ($e.Interval) {
            $okRep = $false
            foreach ($tr in @($t.Triggers)) {
                $rep = $tr.Repetition
                if ($rep -and [string]$rep.Interval -eq $e.Interval) { $okRep = $true }
            }
            if (-not $okRep) { [void]$notes.Add("觸發器沒有 $($e.Interval) 的重複間隔，不會定時執行"); $isFail = $true }
        }
        $st = $t.Settings
        if ($st) {
            if ($st.DisallowStartIfOnBatteries) { [void]$notes.Add('使用電池時不啟動'); $isWarn = $true }
            if ($st.StopIfGoingOnBatteries) { [void]$notes.Add('改用電池時會被停止'); $isWarn = $true }
        }
        $info = Get-ScheduledTaskInfo -TaskName $e.Name -ErrorAction SilentlyContinue
        $when = ''
        if ($info) {
            $lr = $null
            try { $lr = [datetime]$info.LastRunTime } catch { $lr = $null }
            if ($lr -and $lr.Year -ge 2000) { $when = "上次 $($lr.ToString('MM-dd HH:mm'))　結果 $(Format-TaskResult $info.LastTaskResult)" }
            else { $when = '尚未執行過' }
            if (-not $e.Rc) {
                $code = [int64]0
                try { $code = [int64]$info.LastTaskResult } catch { $code = 0 }
                if ($code -lt 0) { $code += 4294967296 }
                if ($code -notin @(0, 267008, 267009, 267011, 267014)) { [void]$notes.Add("上次結果異常 $(Format-TaskResult $code)"); $isWarn = $true }
            }
            if ($e.Interval -and $state -ne 'Disabled') {
                $nx = $null
                try { $nx = [datetime]$info.NextRunTime } catch { $nx = $null }
                if (-not $nx -or $nx.Year -lt 2000) { [void]$notes.Add('沒有下次執行時間（重複觸發可能已失效）'); $isWarn = $true }
            }
        }
        $level = 'PASS'
        if ($isFail) { $level = 'FAIL' } elseif ($isWarn) { $level = 'WARN' }
        $detail = "$($e.Label)　狀態 $state"
        if ($when) { $detail += "　$when" }
        if ($notes.Count -gt 0) { $detail += '　⚠ ' + (@($notes) -join '；') }
        if ($level -eq 'PASS') { [void]$items.Add((New-CheckItem $g $e.Name 'PASS' $detail)) }
        else { [void]$items.Add((New-CheckItem $g $e.Name $level $detail '重新註冊排程（Check -Fix 會處理）' 'tasks' $e.Server)) }
    }
    return $items.ToArray()
}

function Get-CheckRc {
    $g = 'Remote Control'
    $items = New-Object System.Collections.Generic.List[hashtable]
    if (-not $Script:Cfg.Rc.Enabled) { [void]$items.Add((New-CheckItem $g 'Remote Control' 'SKIP' '已停用')); return $items.ToArray() }
    $servers = @(Get-RcServers)
    if ($servers.Count -eq 0) { return $items.ToArray() }
    $snap = Get-ProcSnapshot
    $Script:ConnCache = $null
    $now = Get-UnixNow
    foreach ($srv in $servers) {
        $label = "RC $($srv.Name)"
        if (-not $srv.Enabled) { [void]$items.Add((New-CheckItem $g $label 'SKIP' '已停用（guard.json）')); continue }
        $s = Get-Val $Script:State.rc $srv.Name @{}
        if (Get-Val $s 'off' $false) { [void]$items.Add((New-CheckItem $g $label 'SKIP' '已依指令停止（傳 rc-on 可恢復）')); continue }
        $p = Get-RcPaths $srv
        $run = Read-RunFile $p.Run
        $sup = Test-SupervisorAlive $run
        $child = [int]$run.pid
        $childAlive = ($run.state -eq 'running' -and $child -gt 0 -and (Test-PidAlive $child))
        $outTail = ''
        if (Test-Path -LiteralPath $p.Out) { try { $outTail = Get-FileTailText -Path $p.Out -MaxBytes 65536 } catch { $outTail = '' } }
        $fatal = Get-RcFatal (Get-TextAfterLastStart $outTail)
        if (-not $fatal -and -not $childAlive -and $s.problem -is [System.Collections.IDictionary]) { $fatal = $s.problem }
        $mode = Get-RcLaunchMode $srv
        if (-not $sup) {
            [void]$items.Add((New-CheckItem $g $label 'FAIL' '監督程式（hiddenrun）沒在執行，RC 離線' '排程工作會在登入時啟動它；Check -Fix 會立刻啟動並驗證' 'rcstart' $srv.Name))
        }
        elseif (-not $childAlive) {
            $detail = "監督程式在，但 claude 子程序已結束（結束碼 $($run.lastexit)），$(Format-Ts $run.next 'HH:mm:ss') 重試；啟動方式 $mode"
            if ($fatal) { [void]$items.Add((New-CheckItem $g $label 'FAIL' $detail)) }
            else { [void]$items.Add((New-CheckItem $g $label 'WARN' $detail '稍候會自動重試；持續失敗請看 logs 內的 RC 輸出（debug 包會一併收集）' 'loop' $srv.Name)) }
        }
        else {
            $tree = Get-Descendants -Snap $snap -RootPid $child
            $conns = Get-NetConnPids
            $nConn = @($tree | Where-Object { $conns.ContainsKey([int]$_) }).Count
            $age = $now - [int64]$run.started
            $ageText = Format-Age $run.started
            if ($nConn -gt 0) { [void]$items.Add((New-CheckItem $g $label 'PASS' "運作中　pid $child　$nConn 條對外連線　$ageText 啟動　啟動方式 $mode")) }
            elseif ($age -lt 90) { [void]$items.Add((New-CheckItem $g $label 'INFO' "剛啟動（$age 秒），還在連線　啟動方式 $mode")) }
            else { [void]$items.Add((New-CheckItem $g $label 'WARN' "子程序在跑（pid $child），但沒有任何對外連線　啟動方式 $mode" '多半是網路問題或卡在互動提問；Check -Fix 會讓守護重新驗證' 'loop' $srv.Name)) }
            $dbgAge = 999999
            if (Test-Path -LiteralPath $p.Debug) { $dbgAge = [int]([DateTime]::UtcNow - (Get-Item -LiteralPath $p.Debug).LastWriteTimeUtc).TotalSeconds }
            if ($nConn -gt 0 -and $dbgAge -lt 999999 -and $dbgAge -ge [int]$Script:Cfg.Rc.StaleMin * 60 -and $age -ge [int]$Script:Cfg.Rc.StaleMin * 60) {
                [void]$items.Add((New-CheckItem $g "$label 日誌" 'WARN' "debug log $([int]($dbgAge / 60)) 分鐘沒有活動" '可能已失聯；守護會在閒置時重啟，或傳 restart-rc'))
            }
        }
        if ($fatal) {
            $fix = Get-FixIdForProblem ([string]$fatal.code)
            $detail = [string]$fatal.line
            if ($detail.Length -gt 140) { $detail = $detail.Substring(0, 140) + '…' }
            [void]$items.Add((New-CheckItem $g "$label 需要處理" 'FAIL' "[$($fatal.code)] $detail" ([string]$fatal.hint) $fix $srv.Name))
        }
        $sid = [string](Get-Val $s 'sessionId' '')
        if (-not $sid -and $outTail) { $sid = Find-RcSessionId $outTail }
        if ($sid) { [void]$items.Add((New-CheckItem $g "$label 會話網址" 'INFO' "https://claude.ai/code/$sid")) }
        elseif ($childAlive) { [void]$items.Add((New-CheckItem $g "$label 會話網址" 'INFO' '還沒取得（守護啟動後會記錄）')) }
        $e2e = Get-Val $s 'e2e' $null
        if ($e2e -is [System.Collections.IDictionary]) {
            $lv = 'INFO'
            if ($e2e.ok -eq $true) { $lv = 'PASS' } elseif ($e2e.ok -eq $false) { $lv = 'WARN' }
            [void]$items.Add((New-CheckItem $g "$label 端對端測試" $lv "$($e2e.why)（$(Format-Age $e2e.at)）" $(if ($lv -eq 'WARN') { '訊息沒有送達本機會話：傳 probe 指令重測，或看 RC 輸出' } else { '' })))
        }
        else { [void]$items.Add((New-CheckItem $g "$label 端對端測試" 'INFO' '尚未執行（-Fix 時、或傳 probe 指令會執行）')) }
    }
    return $items.ToArray()
}

function Get-CheckDesktop {
    $g = 'Claude Desktop'
    $items = New-Object System.Collections.Generic.List[hashtable]
    if (-not $Script:Cfg.Desktop.Enabled) { [void]$items.Add((New-CheckItem $g 'Desktop' 'SKIP' '未啟用守護（guard.json 的 Desktop.Enabled=false）')); return $items.ToArray() }
    $snap = Get-ProcSnapshot
    $f = Get-DesktopFacts $snap
    $inst = $f.Inst
    if ($inst.Type -eq 'None') { [void]$items.Add((New-CheckItem $g 'Desktop' 'INFO' '沒有偵測到 Claude Desktop 安裝（只守護 RC）')); return $items.ToArray() }
    [void]$items.Add((New-CheckItem $g '安裝' 'PASS' "$($inst.Type)　版本 $($inst.Version)"))
    if ($Script:State.desktop.userOff) { [void]$items.Add((New-CheckItem $g '執行狀態' 'INFO' '已依指令關閉（傳 desktop-on 恢復）')) }
    elseif (-not $f.Running) { [void]$items.Add((New-CheckItem $g '執行狀態' 'WARN' '沒有在執行' '守護會在下一輪啟動它；Check -Fix 會立刻處理' 'loop')) }
    else {
        $detail = "pid $($f.Main.Pid)　版本 $($f.RunningVersion)"
        if ($f.Responding -eq $false) { [void]$items.Add((New-CheckItem $g '執行狀態' 'WARN' "$detail　無回應" '守護會判斷是否重啟' 'loop')) }
        else { [void]$items.Add((New-CheckItem $g '執行狀態' 'PASS' $detail)) }
        if ($f.RunningVersion -and $inst.Version -and ((Compare-Ver $f.RunningVersion ([string]$inst.Version) 3) -lt 0)) {
            [void]$items.Add((New-CheckItem $g '版本' 'WARN' "執行中 $($f.RunningVersion)，已安裝 $($inst.Version)" '更新後尚未重啟：守護會在閒置時重啟' 'loop'))
        }
    }
    $lt = Get-Val $Script:State.desktop 'latest' @{}
    $latest = [string](Get-Val $lt 'version' '')
    if ($latest -and $inst.Version) {
        $cmp = Compare-Ver ([string]$inst.Version) $latest 3
        if ($null -ne $cmp -and $cmp -lt 0) { [void]$items.Add((New-CheckItem $g '最新版' 'INFO' "已安裝 $($inst.Version)，官方最新 $latest（守護會依 OutdatedGraceHours 處理）")) }
    }
    foreach ($n in @($Script:Cfg.Desktop.Services)) {
        $sv = Get-Service -Name $n -ErrorAction SilentlyContinue
        if ($sv) { [void]$items.Add((New-CheckItem $g "服務 $n" 'INFO' ([string]$sv.Status))) }
    }
    return $items.ToArray()
}

function Get-CheckSystem {
    $g = '系統'
    $items = New-Object System.Collections.Generic.List[hashtable]
    if (Test-Internet) { [void]$items.Add((New-CheckItem $g '網路' 'PASS' '可連到 api.anthropic.com')) }
    else { [void]$items.Add((New-CheckItem $g '網路' 'FAIL' '連不到 api.anthropic.com' '檢查網路、Proxy、防火牆（RC 需要對外 HTTPS 443）')) }
    $pr = @(Get-PendingReboot)
    if ($pr.Count -gt 0) { [void]$items.Add((New-CheckItem $g '待重新啟動' 'INFO' ($pr -join ', ') 'Windows 更新等待重開機：找個適當時間重開（RC 會在登入後自動回來）')) }
    $sl = Get-SleepTimeouts
    if ($null -eq $sl) { [void]$items.Add((New-CheckItem $g '睡眠設定' 'INFO' '讀不到電源設定')) }
    else {
        $detail = "插電 $(Format-SleepSec $sl.AcSec)　電池 $(Format-SleepSec $sl.DcSec)"
        if ($sl.AcSec -eq 0) { [void]$items.Add((New-CheckItem $g '睡眠設定' 'PASS' "$detail（插電時不會睡眠）")) }
        else {
            $hint = '電腦睡著時 RC 會離線（手機連不上）。關閉插電睡眠：powercfg /change standby-timeout-ac 0'
            $fix = ''
            if (-not (Test-HasBattery)) { $fix = 'sleep'; $hint += '（桌機：Check -Fix 可代為設定）' }
            [void]$items.Add((New-CheckItem $g '睡眠設定' 'WARN' $detail $hint $fix))
        }
    }
    $al = Get-AutoLogonInfo
    if ($al.Enabled) { [void]$items.Add((New-CheckItem $g '開機自動登入' 'PASS' "已設定（帳號 $($al.User)）：停電重開後 RC 會自己回來")) }
    else { [void]$items.Add((New-CheckItem $g '開機自動登入' 'INFO' '未設定：電腦重新開機後要先登入 Windows，RC 才會啟動（排程是登入時觸發）。需要無人值守重開機時，用 netplwiz 設定自動登入')) }
    return $items.ToArray()
}

function Get-CheckGuard {
    $g = '守護程式'
    $items = New-Object System.Collections.Generic.List[hashtable]
    $st = Join-Path $Script:P.Logs 'status.txt'
    if (Test-Path -LiteralPath $st) {
        $mins = [int]([DateTime]::UtcNow - (Get-Item -LiteralPath $st).LastWriteTimeUtc).TotalMinutes
        if ($mins -le 45) { [void]$items.Add((New-CheckItem $g '最近一次巡檢' 'PASS' "$mins 分鐘前")) }
        else { [void]$items.Add((New-CheckItem $g '最近一次巡檢' 'WARN' "$mins 分鐘前（應每 20 分鐘一次）" '電腦睡眠或關機時不會巡檢；若一直如此，檢查上方的排程工作' 'tasks')) }
    }
    else { [void]$items.Add((New-CheckItem $g '最近一次巡檢' 'INFO' '還沒有狀態檔（剛安裝時正常）')) }
    if (Test-DebugActive) { [void]$items.Add((New-CheckItem $g 'DEBUG 記錄' 'INFO' "開啟中，到 $(Format-Ts $Script:State.guard.debugUntil 'HH:mm') 自動關閉")) }
    $lc = $Script:State.lastCommand
    if ($lc -and $lc.cmd) { [void]$items.Add((New-CheckItem $g '最近指令' 'INFO' "$($lc.cmd)（$(Format-Age $lc.at)）→ $($lc.result)")) }
    return $items.ToArray()
}

# 全部檢查。$OnGroup：每組完成時呼叫 { param($GroupFn, $Items) }，讓畫面邊做邊顯示
function Get-GuardCheckItems {
    param([scriptblock]$OnGroup)
    $all = New-Object System.Collections.Generic.List[hashtable]
    $groups = @('Get-CheckInstall', 'Get-CheckConfig', 'Get-CheckCli', 'Get-CheckClaudeFiles', 'Get-CheckTasks', 'Get-CheckRc', 'Get-CheckDesktop', 'Get-CheckSystem', 'Get-CheckGuard')
    foreach ($fn in $groups) {
        $part = @()
        try { $part = @(& $fn) }
        catch {
            Write-GuardLog -Level ERROR -Msg "檢查 $fn 時發生錯誤：$($_.Exception.Message)`n$($_.ScriptStackTrace)"
            $part = @(New-CheckItem $fn '檢查過程出錯' 'WARN' $_.Exception.Message '這是 ClaudeGuard 自己的問題：請產生除錯包（Debug-ClaudeGuard.cmd）')
        }
        $part = @($part | Where-Object { $_ -is [hashtable] })
        foreach ($it in $part) { [void]$all.Add($it) }
        if ($OnGroup) { try { & $OnGroup $fn $part } catch { } }
    }
    return $all.ToArray()
}

function Get-CheckCounts {
    param([object[]]$Items)
    $c = @{ PASS = 0; WARN = 0; FAIL = 0; SKIP = 0; INFO = 0 }
    foreach ($it in @($Items)) { if ($it -is [hashtable] -and $c.ContainsKey([string]$it.Level)) { $c[[string]$it.Level]++ } }
    return $c
}

#endregion

#region ── 檢查：畫面、存檔、自動修復 ───────────────────────────────────────────

$Script:CheckTag = @{ PASS = ' OK '; WARN = '注意'; FAIL = '失敗'; SKIP = '略過'; INFO = '資訊' }
$Script:CheckColor = @{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red'; SKIP = 'DarkGray'; INFO = 'Cyan' }
$Script:CheckGroupTitle = @{
    'Get-CheckInstall' = '安裝'; 'Get-CheckConfig' = '設定'; 'Get-CheckCli' = 'Claude Code CLI'; 'Get-CheckClaudeFiles' = 'Claude 檔案（唯讀）'
    'Get-CheckTasks' = '排程工作'; 'Get-CheckRc' = 'Remote Control'; 'Get-CheckDesktop' = 'Claude Desktop'; 'Get-CheckSystem' = '系統'; 'Get-CheckGuard' = '守護程式'
}
# 自動修復的順序（前面的是後面的前提）；loop 類（Desktop／RC 重啟）由守護迴圈處理，不在這裡
$Script:CheckFixOrder = @('helper', 'cli', 'login', 'relogin', 'bypass', 'resume', 'tasks', 'sleep', 'firstrun', 'rcstart')
$Script:FixTitle = @{
    helper = '重新編譯 hiddenrun.exe'; cli = '安裝 Claude Code CLI'; login = '登入 claude.ai'; relogin = '登出再重新登入 claude.ai'
    bypass = '設定免核准（skipDangerousModePermissionPrompt）'; resume = '恢復守護'; tasks = '重新註冊排程工作'; sleep = '插電時不自動睡眠'
    firstrun = 'RC 首次設定（要在新視窗回答 y）'; rcstart = '啟動 RC 伺服器'
}
$Script:LoopHook = $null
$Script:LastProgress = ''

function Write-Ui {
    param([string]$Text = '', [string]$Color = '', [switch]$NoNewline)
    if (-not $Script:Console) { return }
    if ($Color) { Write-Host $Text -ForegroundColor $Color -NoNewline:$NoNewline }
    else { Write-Host $Text -NoNewline:$NoNewline }
}

# -IgnoreYes：安全相關的同意（例如免核准模式）不接受 -Yes 的一律同意，一定要本人回答
function Read-YesNo {
    param([string]$Question, [bool]$Default = $true, [switch]$IgnoreYes)
    if ($Yes.IsPresent -and -not $IgnoreYes) { return $true }
    if (-not $Script:Console) { return $Default }
    $suffix = '[y/N]'
    if ($Default) { $suffix = '[Y/n]' }
    $ans = Read-Host "$Question $suffix"
    if (-not $ans) { return $Default }
    return ($ans -match '^(y|yes|是|好)$')
}

function Write-CheckLine {
    param([hashtable]$It)
    if (-not $Script:Console) { return }
    $lv = [string]$It.Level
    Write-Host ('  [{0}] ' -f $Script:CheckTag[$lv]) -NoNewline -ForegroundColor $Script:CheckColor[$lv]
    if ($It.Detail) { Write-Host ('{0}　{1}' -f $It.Name, $It.Detail) } else { Write-Host ([string]$It.Name) }
    if ($It.Hint -and ($lv -eq 'WARN' -or $lv -eq 'FAIL')) { Write-Host ('         → {0}' -f $It.Hint) -ForegroundColor DarkYellow }
}

function Write-CheckGroup {
    param([string]$Fn, [object[]]$Items)
    if (-not $Script:Console) { return }
    $title = $Script:CheckGroupTitle[$Fn]
    if (-not $title) { $title = $Fn }
    Write-Host ''
    Write-Host "[$title]" -ForegroundColor White
    foreach ($it in @($Items)) { Write-CheckLine $it }
}

function Format-CheckText {
    param([object[]]$Items, [string]$Title = '檢查報告')
    $L = New-Object System.Collections.Generic.List[string]
    $c = Get-CheckCounts $Items
    $L.Add("ClaudeGuard $Title　$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')　$env:COMPUTERNAME　v$Script:GuardVersion")
    $L.Add("結果：通過 $($c.PASS)　注意 $($c.WARN)　失敗 $($c.FAIL)　（略過 $($c.SKIP)、資訊 $($c.INFO)）")
    $cur = ''
    foreach ($it in @($Items)) {
        if ($it.Group -ne $cur) { $cur = [string]$it.Group; $L.Add(''); $L.Add("[$cur]") }
        $line = '  [{0}] {1}' -f $Script:CheckTag[[string]$it.Level], $it.Name
        if ($it.Detail) { $line += '　' + $it.Detail }
        $L.Add($line)
        if ($it.Hint -and ($it.Level -eq 'WARN' -or $it.Level -eq 'FAIL')) { $L.Add('         → ' + $it.Hint) }
    }
    return ($L -join "`r`n") + "`r`n"
}

# 存 logs\check.txt（最新）、check-時間.txt（保留 10 份）、check.json（給狀態檔用）；有同步資料夾時放一份遮蔽過的 check.txt
function Save-CheckResult {
    param([object[]]$Items, [string]$Kind = 'check')
    $text = Format-CheckText -Items $Items
    $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
    $latest = Join-Path $Script:P.Logs 'check.txt'
    Write-TextAtomic -Path $latest -Text $text -Bom
    Write-TextAtomic -Path (Join-Path $Script:P.Logs "check-$ts.txt") -Text $text -Bom
    Get-ChildItem -LiteralPath $Script:P.Logs -Filter 'check-*.txt' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -Skip 10 | Remove-Item -Force -ErrorAction SilentlyContinue
    $slim = @($Items | ForEach-Object { @{ Group = $_.Group; Name = $_.Name; Level = $_.Level; Detail = $_.Detail; Hint = $_.Hint; FixId = $_.FixId } })
    Write-JsonFile -Path (Join-Path $Script:P.Logs 'check.json') -Obj @{ at = (Get-UnixNow); version = $Script:GuardVersion; kind = $Kind; counts = (Get-CheckCounts $Items); items = $slim }
    if ($Script:P.SyncHost) {
        try { Write-TextAtomic -Path (Join-Path $Script:P.SyncHost 'check.txt') -Text (Protect-Text -Text $text -Level Sync) -Bom }
        catch { Write-GuardLog -Level WARN -Msg "寫入同步資料夾檢查報告失敗：$($_.Exception.Message)" }
    }
    return $latest
}

function Show-CheckSummary {
    param([object[]]$Items, [string]$Path = '')
    if (-not $Script:Console) { return }
    $c = Get-CheckCounts $Items
    $color = 'Green'
    if ($c.FAIL -gt 0) { $color = 'Red' } elseif ($c.WARN -gt 0) { $color = 'Yellow' }
    Write-Host ''
    Write-Host ('結果：通過 {0}　注意 {1}　失敗 {2}　（略過 {3}、資訊 {4}）' -f $c.PASS, $c.WARN, $c.FAIL, $c.SKIP, $c.INFO) -ForegroundColor $color
    if ($Path) { Write-Host "報告：$Path" }
}

# 所有 RC 伺服器目前的會話網址（給最後的摘要用）
function Get-RcSessionUrls {
    $urls = New-Object System.Collections.Generic.List[string]
    foreach ($srv in @(Get-RcServers)) {
        if (-not $srv.Enabled) { continue }
        $s = Get-Val $Script:State.rc $srv.Name @{}
        $sid = [string](Get-Val $s 'sessionId' '')
        if ($sid -and (Get-Val $s 'status' '') -eq 'UP') { [void]$urls.Add("$($srv.Name)：https://claude.ai/code/$sid") }
    }
    return $urls.ToArray()
}

function Get-LoopProgressLine {
    $parts = New-Object System.Collections.Generic.List[string]
    if ($Script:Cfg.Desktop.Enabled) { [void]$parts.Add('Desktop：' + (Format-Val $Script:State.desktop.summary)) }
    foreach ($srv in @(Get-RcServers)) {
        if (-not $srv.Enabled) { continue }
        $s = Get-Val $Script:State.rc $srv.Name @{}
        [void]$parts.Add("RC $($srv.Name)：$(Format-Val $s.status) $([string]$s.summary)")
    }
    return (@($parts) -join '　｜　')
}

# ── 共用：同一時間只允許一個守護程序（與一般巡檢用同一個 mutex）─────────

function Enter-GuardMutex {
    param([int]$WaitSec = 0)
    $m = New-Object System.Threading.Mutex($false, 'Local\ClaudeGuard-Main')
    $owned = $false
    try { $owned = $m.WaitOne([TimeSpan]::FromSeconds([Math]::Max(0, $WaitSec))) }
    catch [System.Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { $m.Dispose(); return $null }
    return $m
}

function Exit-GuardMutex {
    param($M)
    if ($M) {
        try { $M.ReleaseMutex() } catch { }
        $M.Dispose()
    }
}

# 取得鎖 → 重新載入最新狀態 → 執行修改 → 存檔。拿不到鎖時不寫入（避免用舊資料蓋掉正在運作的守護程序）
function Invoke-WithStateLock {
    param([scriptblock]$Action, [int]$WaitSec = 30)
    $m = Enter-GuardMutex -WaitSec $WaitSec
    if (-not $m) {
        Write-GuardLog -Level WARN -Msg '另一個守護程序佔用中，狀態變更未儲存'
        return $false
    }
    try {
        Import-State
        & $Action
        Save-State
    }
    finally { Exit-GuardMutex $m }
    return $true
}

# ── 自動修復的動作 ──────────────────────────────────────────────────────────

# 寫入 guard.json 的一個值（guard.json 是 ClaudeGuard 自己的檔案；解析不了就不動它）
function Set-GuardConfigValue {
    param([string[]]$KeyPath, $Value)
    try {
        $cfg = $null
        if (Test-Path -LiteralPath $Script:P.Config) { $cfg = Read-JsonFile $Script:P.Config }
        if (-not ($cfg -is [hashtable])) { $cfg = @{} }
        $cur = $cfg
        $mem = $Script:Cfg
        for ($i = 0; $i -lt $KeyPath.Count - 1; $i++) {
            $k = $KeyPath[$i]
            if (-not ($cur[$k] -is [hashtable])) { $cur[$k] = @{} }
            $cur = $cur[$k]
            if ($mem -is [hashtable]) {
                if (-not ($mem[$k] -is [hashtable])) { $mem[$k] = @{} }
                $mem = $mem[$k]
            }
        }
        $last = $KeyPath[$KeyPath.Count - 1]
        $cur[$last] = $Value
        if ($mem -is [hashtable]) { $mem[$last] = $Value }
        Write-JsonFile -Path $Script:P.Config -Obj $cfg
        return $true
    }
    catch {
        Write-GuardLog -Level WARN -Msg "無法更新 guard.json：$($_.Exception.Message)"
        return $false
    }
}

function Build-HiddenRun {
    param([string]$HomeDir)
    $res = @{ ok = $false; msg = '' }
    $src = Join-Path $HomeDir 'hiddenrun.cs'
    if (-not (Test-Path -LiteralPath $src)) { $res.msg = "找不到原始碼 $src"; return $res }
    $csc = $null
    foreach ($fw in @('Framework64', 'FrameworkArm64', 'Framework')) {
        $c = Join-Path $env:WINDIR "Microsoft.NET\$fw\v4.0.30319\csc.exe"
        if (Test-Path -LiteralPath $c) { $csc = $c; break }
    }
    $exe = Join-Path $HomeDir 'hiddenrun.exe'
    $newExe = Join-Path $HomeDir 'hiddenrun.new.exe'
    Remove-Item -LiteralPath $newExe -Force -ErrorAction SilentlyContinue
    if ($csc) {
        # /codepage:65001：原始碼是 UTF-8（含中文訊息），避免中文 Windows 以 Big5 讀取而編譯失敗
        $r = Invoke-Exe -File $csc -Arguments @('/nologo', '/codepage:65001', '/target:winexe', '/optimize+', "/out:$newExe", $src) -TimeoutSec 240
        if ($r.Code -ne 0 -or -not (Test-Path -LiteralPath $newExe)) {
            $o = (($r.Out + ' ' + $r.Err).Trim() -replace '\s+', ' ')
            if ($o.Length -gt 600) { $o = $o.Substring(0, 600) + '…' }
            $res.msg = "編譯失敗（結束碼 $($r.Code)）：$o"
            return $res
        }
    }
    else {
        try { Add-Type -TypeDefinition ([IO.File]::ReadAllText($src, [Text.Encoding]::UTF8)) -OutputAssembly $newExe -OutputType WindowsApplication }
        catch { $res.msg = "找不到 csc.exe，用 Add-Type 編譯也失敗：$($_.Exception.Message)"; return $res }
    }
    $av = '多半是被防毒軟體（含 Windows 安全性）攔截或隔離：到「Windows 安全性 → 病毒與威脅防護 → 保護歷程記錄」還原，並把 ' + $HomeDir + ' 加入排除項目，然後重新安裝'
    if (-not (Test-Path -LiteralPath $newExe)) { $res.msg = "編譯完成後檔案不見了。$av"; return $res }
    $code = -1
    try {
        $st = Start-Process -FilePath $newExe -ArgumentList 'selftest' -Wait -PassThru
        $code = $st.ExitCode
    }
    catch { $res.msg = "編譯出的 hiddenrun.exe 無法執行：$($_.Exception.Message)。$av"; return $res }
    if ($code -ne 0) { $res.msg = "hiddenrun.exe 自我測試失敗（結束碼 $code）。$av"; return $res }
    if (Test-Path -LiteralPath $exe) {
        # 執行中的 exe（RC 監督程式）不能覆蓋但可以改名；舊檔之後由巡檢清掉
        try { Move-Item -LiteralPath $exe -Destination (Join-Path $HomeDir ('hiddenrun.old-' + (Get-Date -Format 'yyyyMMddHHmmss') + '.exe')) -Force }
        catch { $res.msg = "無法替換舊的 hiddenrun.exe：$($_.Exception.Message)"; return $res }
    }
    Move-Item -LiteralPath $newExe -Destination $exe -Force
    $res.ok = $true
    $res.msg = $exe
    return $res
}

# 官方 CLI 安裝程式（irm https://claude.ai/install.ps1 | iex），在獨立的 PowerShell 裡執行；回傳 CLI 路徑或 ''
function Install-ClaudeCli {
    $cmd = '[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12; irm https://claude.ai/install.ps1 | iex'
    Write-GuardLog -Level ACT -Msg '安裝 Claude Code CLI（官方安裝程式）'
    $r = Invoke-Exe -File (Get-PowerShellExe) -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmd) -TimeoutSec 900
    $o = (($r.Out + ' ' + $r.Err).Trim() -replace '\s+', ' ')
    if ($o.Length -gt 300) { $o = $o.Substring(0, 300) + '…' }
    Write-GuardLog -Level INFO -Msg "CLI 安裝程式結束碼 $($r.Code)：$o"
    return (Find-ClaudeCli)
}

# 桌機插電時不睡眠。回傳 @{ ok; msg; prevSec }
function Set-AcSleepNever {
    $res = @{ ok = $false; msg = ''; prevSec = -1 }
    $before = Get-SleepTimeouts
    if ($null -eq $before) { $res.msg = '讀不到目前的電源設定'; return $res }
    if ($before.AcSec -eq 0) { $res.ok = $true; $res.msg = '插電時本來就不睡眠'; return $res }
    $r = Invoke-Exe -File (Join-Path $env:WINDIR 'System32\powercfg.exe') -Arguments @('/change', 'standby-timeout-ac', '0') -TimeoutSec 20
    $after = Get-SleepTimeouts
    if ($r.Code -eq 0 -and $after -and $after.AcSec -eq 0) {
        $res.ok = $true
        $res.prevSec = $before.AcSec
        $res.msg = "插電睡眠 $(Format-SleepSec $before.AcSec) → 從不"
    }
    else { $res.msg = "powercfg 結束碼 $($r.Code) $($r.Err)" }
    return $res
}

# RC 首次設定：開一個 Claude 視窗，讓使用者回答「Enable Remote Control?」與「Trust …?」。
# 偵測到會話網址（代表兩個問題都答完、伺服器已連上）就自動送 Ctrl+C 關掉視窗。回傳 @{ done = @(名稱); failed = @(名稱) }
function Invoke-FirstRun {
    param([string[]]$Names = @(), [int]$TimeoutMin = 8)
    $res = @{ done = @(); failed = @() }
    $cli = Get-Cli -Refresh
    if (-not $cli) {
        Write-Ui '找不到 Claude Code CLI。請先執行：irm https://claude.ai/install.ps1 | iex，然後 claude auth login' Yellow
        return $res
    }
    foreach ($srv in @(Get-RcServers)) {
        if (-not $srv.Enabled) { continue }
        if ($Names.Count -gt 0 -and $Names -notcontains $srv.Name) { continue }
        $p = Get-RcPaths $srv
        # 先請守護中的同一台伺服器停下來，避免同資料夾兩個伺服器
        New-Item -ItemType File -Path $p.Stop -Force | Out-Null
        $run = Read-RunFile $p.Run
        $oldChild = [int]$run.pid
        if ($oldChild -gt 0 -and (Test-ProcStartedUnix -ProcId $oldChild -Unix ([int64]$run.started))) { [void](Wait-PidsExit -Pids @($oldChild) -Seconds 40) }
        if (-not (Test-Path -LiteralPath $srv.Dir)) { New-Item -ItemType Directory -Path $srv.Dir -Force | Out-Null }
        $dbgFile = Join-Path $Script:P.RcDir ($srv.Name + '.first.debug.log')
        Remove-Item -LiteralPath $dbgFile -Force -ErrorAction SilentlyContinue
        $argList = @('remote-control', '--name', $srv.Title)
        $mode = Get-RcEffectivePermMode $srv
        if ($mode) { $argList += @('--permission-mode', $mode) }
        $argList += @('--debug-file', $dbgFile)
        Write-Ui ''
        Write-Ui "=== RC 首次設定：$($srv.Name)（$($srv.Dir)）===" Cyan
        Write-Ui '會跳出一個新視窗，請在那個視窗回答：' -NoNewline
        Write-Ui '「Enable Remote Control?」→ y；「Trust …?」→ y。' Yellow
        Write-Ui '看到會話網址後會自動關閉視窗（沒有自動關閉時，請在該視窗按 Ctrl+C）。'
        $proc = $null
        try { $proc = Start-Process -FilePath $cli -ArgumentList (ConvertTo-ArgString $argList) -WorkingDirectory $srv.Dir -PassThru }
        catch {
            Write-Ui "  無法開啟視窗：$($_.Exception.Message)" Red
            Remove-Item -LiteralPath $p.Stop -Force -ErrorAction SilentlyContinue
            $res.failed += $srv.Name
            continue
        }
        $deadline = (Get-Date).AddMinutes($TimeoutMin)
        $seenSince = $null
        $lastNote = Get-Date
        $connected = $false
        while (-not $proc.HasExited) {
            if ((Get-Date) -gt $deadline) { Write-Ui "  等待超過 $TimeoutMin 分鐘，關閉視窗" Yellow; break }
            Start-Sleep -Seconds 2
            $txt = ''
            if (Test-Path -LiteralPath $dbgFile) { try { $txt = Get-FileTailText -Path $dbgFile -MaxBytes 262144 } catch { $txt = '' } }
            if (Find-RcSessionId $txt) {
                if (-not $seenSince) { $seenSince = Get-Date }
                elseif (((Get-Date) - $seenSince).TotalSeconds -ge 6) { $connected = $true; break }
            }
            if (((Get-Date) - $lastNote).TotalSeconds -ge 45) {
                Write-Ui '  還在等你在新視窗回答 y …' DarkGray
                $lastNote = Get-Date
            }
        }
        if (-not $proc.HasExited) {
            if ($connected) { Write-Ui '  已連線，自動關閉視窗' Green }
            [void](Invoke-Helper -Arguments @('ctrlc', [string]$proc.Id, '--wait', '20') -TimeoutSec 30)
            if (-not $proc.HasExited) { Stop-PidTree -ProcId $proc.Id -Force }
        }
        Remove-Item -LiteralPath $p.Stop -Force -ErrorAction SilentlyContinue
        $s = Get-SubDict $Script:State.rc $srv.Name
        $s.problem = $null
        if ($connected) { $res.done += $srv.Name } else { $res.failed += $srv.Name }
    }
    return $res
}

# 執行一項自動修復。回傳 @{ ok; msg }；需要使用者操作的項目（登入、首次設定）只在互動視窗執行
function Invoke-CheckFix {
    param([string]$FixId, [string[]]$Targets = @())
    $r = @{ ok = $false; msg = '' }
    try {
        if ($FixId -eq 'helper') {
            $b = Build-HiddenRun -HomeDir $Script:P.Home
            $r.ok = $b.ok
            $r.msg = $b.msg
        }
        elseif ($FixId -eq 'cli') {
            $cli = Install-ClaudeCli
            if ($cli) { $r.ok = $true; $r.msg = "已安裝：$cli"; [void](Get-Cli -Refresh) }
            else { $r.msg = '安裝失敗；請手動執行 irm https://claude.ai/install.ps1 | iex' }
        }
        elseif ($FixId -eq 'login' -or $FixId -eq 'relogin') {
            $cli = Get-Cli
            if (-not $cli) { $r.msg = '找不到 CLI' }
            elseif (-not $Script:Console) { $r.msg = '需要在視窗中操作：請執行開始功能表「ClaudeGuard 檢查並修復」' }
            else {
                if ($FixId -eq 'relogin') {
                    if (-not (Read-YesNo '要先登出再重新登入嗎（官方建議的做法，用來刷新帳號權限）？')) { $r.msg = '已略過'; return $r }
                    & $cli auth logout
                }
                Write-Ui '  會開啟瀏覽器：請選 claude.ai 帳號並完成授權，完成後回到這個視窗。' Yellow
                & $cli auth login
                $a = Get-AuthStatus $cli
                $r.ok = ($a.ok -eq $true)
                if ($r.ok) { $r.msg = '已登入' } else { $r.msg = '登入後仍檢查不到 claude.ai 登入狀態' }
            }
        }
        elseif ($FixId -eq 'bypass') {
            $accepted = [bool]$Script:Cfg.Rc.BypassAccepted
            if (-not $accepted) {
                if (-not $Script:Console) { $r.msg = '尚未同意免核准設定（需要你在視窗中確認）'; return $r }
                Write-Ui '  免核准模式（bypassPermissions）：RC 會話裡的指令與檔案修改都不再詢問，等於手機上的訊息可以直接操作這台電腦。' Yellow
                Write-Ui '  要啟用，需在 ~/.claude/settings.json 加一行 "skipDangerousModePermissionPrompt": true（只動這一行，並先備份）。'
                $accepted = Read-YesNo '要這樣設定嗎？' $false -IgnoreYes
                if (-not $accepted) { $r.msg = '未同意，維持現狀（RC 會改成每個動作都在手機核准）'; return $r }
            }
            $b = Set-ClaudeSettingBool -Key $Script:ClaudeBypassKey -Value $true
            if ($b.ok) {
                $r.ok = $true
                if ($b.changed) { $r.msg = '已設定（備份：' + $b.backup + '）'; [void](Set-GuardConfigValue -KeyPath @('Install', 'BypassAddedByGuard') -Value $true) }
                else { $r.msg = '本來就已設定' }
                [void](Set-GuardConfigValue -KeyPath @('Rc', 'BypassAccepted') -Value $true)
            }
            else { $r.msg = '沒有修改：' + $b.reason }
        }
        elseif ($FixId -eq 'resume') {
            if (Read-YesNo '守護目前是暫停的，要恢復嗎？') {
                $Script:State.guard.paused = $false
                $r.ok = $true
                $r.msg = '已恢復'
            }
            else { $r.msg = '維持暫停' }
        }
        elseif ($FixId -eq 'tasks') {
            $failed = Register-GuardTasks
            $r.ok = ($failed -eq 0)
            if ($r.ok) { $r.msg = '已重新註冊' } else { $r.msg = "$failed 項註冊失敗（見上方訊息；常見原因：群組原則限制）" }
        }
        elseif ($FixId -eq 'sleep') {
            $b = Set-AcSleepNever
            $r.ok = $b.ok
            $r.msg = $b.msg
            if ($b.ok -and $b.prevSec -ge 0) { [void](Set-GuardConfigValue -KeyPath @('Install', 'PrevAcSleepSec') -Value $b.prevSec) }
        }
        elseif ($FixId -eq 'firstrun') {
            if (-not $Script:Console) { $r.msg = '需要在視窗中回答問題：請執行開始功能表「ClaudeGuard 檢查並修復」'; return $r }
            $fr = Invoke-FirstRun -Names $Targets
            $r.ok = (@($fr.failed).Count -eq 0 -and @($fr.done).Count -gt 0)
            $r.msg = "完成 $(@($fr.done) -join '、')"
            if (@($fr.failed).Count -gt 0) { $r.msg += "；未完成 $(@($fr.failed) -join '、')" }
        }
        elseif ($FixId -eq 'rcstart') {
            $msgs = @()
            foreach ($t in $Targets) {
                Wait-RcLaunchGap
                $msgs += (Start-RcServer -Name $t)
            }
            $r.ok = $true
            $r.msg = ($msgs -join '；')
        }
        else { $r.msg = "不認得的修復類型 $FixId" }
    }
    catch {
        $r.msg = $_.Exception.Message
        Write-GuardLog -Level ERROR -Msg "自動修復 $FixId 失敗：$($_.Exception.Message)`n$($_.ScriptStackTrace)"
    }
    return $r
}

function Get-FixPlan {
    param([object[]]$Bad)
    $plan = New-Object System.Collections.Generic.List[hashtable]
    foreach ($id in $Script:CheckFixOrder) {
        $hits = @($Bad | Where-Object { $_.FixId -eq $id })
        if ($hits.Count -eq 0) { continue }
        $targets = @($hits | ForEach-Object { [string]$_.Target } | Where-Object { $_ } | Select-Object -Unique)
        [void]$plan.Add(@{ FixId = $id; Targets = $targets })
    }
    return $plan.ToArray()
}

# 有沒有 RC 伺服器還沒做過（或最近沒通過）端對端測試
function Test-NeedProbe {
    if (-not $Script:Cfg.Rc.Enabled -or -not $Script:Cfg.Rc.E2E.Enabled) { return $false }
    $now = Get-UnixNow
    foreach ($srv in @(Get-RcServers)) {
        if (-not $srv.Enabled) { continue }
        $s = Get-Val $Script:State.rc $srv.Name @{}
        if (Get-Val $s 'off' $false) { continue }
        $e = Get-Val $s 'e2e' $null
        if (-not ($e -is [System.Collections.IDictionary])) { return $true }
        if ($e.ok -eq $false) { return $true }
        if ($e.ok -eq $true -and ($now - [int64]$e.at) -gt 1800) { return $true }
    }
    return $false
}

# 另一個守護程序在處理時：只觀察（重讀 state.json），不動任何東西
function Wait-GuardObserve {
    param([int]$Minutes)
    $deadline = (Get-UnixNow) + [Math]::Max(1, $Minutes) * 60
    $last = ''
    while ((Get-UnixNow) -lt $deadline) {
        Start-Sleep -Seconds 15
        Import-State
        $line = Get-LoopProgressLine
        if ($line -ne $last) { $last = $line; Write-Ui ('  ' + (Get-Date -Format 'HH:mm:ss') + '  ' + $line) DarkGray }
        $busy = @(Get-RcServers | Where-Object { $_.Enabled } | Where-Object {
                $st = [string](Get-Val (Get-Val $Script:State.rc $_.Name @{}) 'status' '')
                $st -in @('STARTING', 'BACKOFF', 'DOWN', 'VERIFYING', '')
            })
        if ($busy.Count -eq 0) { break }
    }
}

# 檢查；加 -Fix 時：發現問題 → 自動修 → 讓守護跑到全部正常 → 再檢查（最多 5 輪、最多等 $WaitMin 分鐘；修一輪沒有進展就停）
function Invoke-GuardCheck {
    param([switch]$Fix, [int]$WaitMin = 10)
    $result = @{ Items = @(); Counts = @{}; Path = ''; Exit = 0; Fixes = @() }
    Write-Ui ''
    Write-Ui '══ ClaudeGuard 檢查 ══' Cyan
    $onGroup = { param($fn, $its) Write-CheckGroup $fn $its }
    $items = @(Get-GuardCheckItems -OnGroup $onGroup)
    if (-not $Fix) {
        $result.Items = $items
        $result.Counts = Get-CheckCounts $items
        $result.Path = Save-CheckResult -Items $items
        Show-CheckSummary -Items $items -Path $result.Path
        if ($result.Counts.FAIL -gt 0) { $result.Exit = 1 }
        Write-GuardLog -Level INFO -Msg "檢查完成：通過 $($result.Counts.PASS)／注意 $($result.Counts.WARN)／失敗 $($result.Counts.FAIL)"
        return $result
    }

    $bad0 = @($items | Where-Object { $_.Level -eq 'FAIL' -or $_.Level -eq 'WARN' })
    if ($bad0.Count -eq 0 -and -not (Test-NeedProbe)) {
        Write-Ui ''
        Write-Ui '全部正常，不需要修復。' Green
    }
    else {
        $mutex = Enter-GuardMutex -WaitSec 3
        if (-not $mutex) {
            Write-Ui ''
            Write-Ui '另一個守護程序正在處理，等它完成（最多 3 分鐘）…' Yellow
            $mutex = Enter-GuardMutex -WaitSec 177
        }
        if (-not $mutex) {
            Write-Ui '它還在處理，改為只觀察（不修改任何東西）。' Yellow
            Wait-GuardObserve -Minutes $WaitMin
            $items = @(Get-GuardCheckItems)
        }
        else {
            $savedLoopMax = $Script:Cfg.LoopMaxMin
            try {
                Import-State     # 檢查花了一段時間：先用磁碟上最新的狀態，避免蓋掉別的守護程序剛寫的內容
                $attempted = @{}
                $prevSig = ''
                $deadline = (Get-UnixNow) + [Math]::Max(1, $WaitMin) * 60
                for ($round = 1; $round -le 5; $round++) {
                    $bad = @($items | Where-Object { $_.Level -eq 'FAIL' -or $_.Level -eq 'WARN' })
                    $needProbe = Test-NeedProbe
                    if ($bad.Count -eq 0 -and -not $needProbe) { break }
                    $sig = (@($bad | ForEach-Object { "$($_.Name)|$($_.Level)" }) -join ';') + "|$needProbe"
                    if ($round -gt 1 -and $sig -eq $prevSig) { break }   # 修過一輪沒有進展：不重複做同樣的事
                    $prevSig = $sig
                    Write-Ui ''
                    Write-Ui "── 自動修復 第 $round 輪 ──" Cyan
                    foreach ($fx in @(Get-FixPlan $bad)) {
                        $key = "$($fx.FixId):$(@($fx.Targets) -join ',')"
                        if ($attempted.ContainsKey($key)) { continue }
                        $attempted[$key] = $true
                        $title = $Script:FixTitle[$fx.FixId]
                        if (-not $title) { $title = $fx.FixId }
                        Write-Ui "  ▶ $title" White
                        $fr = Invoke-CheckFix -FixId $fx.FixId -Targets $fx.Targets
                        $color = 'Yellow'
                        $mark = '未完成'
                        if ($fr.ok) { $color = 'Green'; $mark = '完成' }
                        Write-Ui "    $mark　$($fr.msg)" $color
                        $result.Fixes += "$($fx.FixId)：$mark $($fr.msg)"
                        Write-GuardLog -Level ACT -Msg "自動修復 $($fx.FixId)（$mark）：$($fr.msg)"
                    }
                    # 讓守護跑一輪：啟動／重啟 RC 與 Desktop、驗證、必要時端對端測試
                    # 人工步驟（登入、首次設定）可能用掉大半時間：至少留 3 分鐘（或 WaitMin 本身較短時取它）給守護驗證
                    $remain = $deadline - (Get-UnixNow)
                    $floor = [Math]::Min(180, [Math]::Max(1, $WaitMin) * 60)
                    if ($remain -lt $floor) { $remain = $floor }
                    $Script:Cfg.LoopMaxMin = [Math]::Max(1, [int][Math]::Ceiling($remain / 60))
                    $Script:Incident = $true
                    if ($needProbe) { $Script:ForceProbe = $true }
                    $Script:LastProgress = ''
                    $Script:LoopHook = { $ln = Get-LoopProgressLine; if ($ln -ne $Script:LastProgress) { $Script:LastProgress = $ln; Write-Ui ('  ' + (Get-Date -Format 'HH:mm:ss') + '  ' + $ln) DarkGray } }
                    Write-Ui "  ▶ 讓守護程式驗證 Desktop 與 RC（最多等 $($Script:Cfg.LoopMaxMin) 分鐘）" White
                    try { Invoke-GuardLoop -Reason 'Check' }
                    catch { Write-GuardLog -Level ERROR -Msg "Check 的守護迴圈出錯：$($_.Exception.Message)`n$($_.ScriptStackTrace)" }
                    $Script:LoopHook = $null
                    $items = @(Get-GuardCheckItems)
                    if ((Get-UnixNow) -ge $deadline) { break }
                }
            }
            finally {
                $Script:Cfg.LoopMaxMin = $savedLoopMax
                $Script:LoopHook = $null
                Save-State
                Write-Status
                Exit-GuardMutex $mutex
            }
        }
        # 修復後的結果：只列還有問題的項目
        Write-Ui ''
        Write-Ui '══ 修復後再檢查 ══' Cyan
        $left = @($items | Where-Object { $_.Level -eq 'FAIL' -or $_.Level -eq 'WARN' })
        if ($left.Count -eq 0) { Write-Ui '  沒有需要處理的項目。' Green }
        foreach ($it in $left) { Write-CheckLine $it }
    }
    $result.Items = $items
    $result.Counts = Get-CheckCounts $items
    $result.Path = Save-CheckResult -Items $items -Kind 'fix'
    Show-CheckSummary -Items $items -Path $result.Path
    $urls = @(Get-RcSessionUrls)
    foreach ($u in $urls) { Write-Ui "RC 已連線　$u" Green }
    if ($result.Counts.FAIL -gt 0) { $result.Exit = 1 }
    Write-GuardLog -Level INFO -Msg "檢查並修復完成：通過 $($result.Counts.PASS)／注意 $($result.Counts.WARN)／失敗 $($result.Counts.FAIL)"
    return $result
}

#endregion

#region ── DEBUG：遮蔽個資、除錯包 ───────────────────────────────────────────────

# 遮蔽憑證與個資。
#   Share（預設）：要交給別人看的除錯包。再遮蔽會話網址／ID、路徑中的使用者名稱、電腦名稱
#   Sync：放進雲端同步資料夾、給自己的裝置看的報告。保留路徑、主機名稱與會話網址（和 status.txt 相同層級）
function Protect-Text {
    param([string]$Text, [ValidateSet('Share', 'Sync')][string]$Level = 'Share')
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $opt = [Text.RegularExpressions.RegexOptions]::IgnoreCase
    $t = $Text
    $t = [regex]::Replace($t, 'sk-ant-[A-Za-z0-9_\-]{8,}', 'sk-ant-<已遮蔽>')
    $t = [regex]::Replace($t, '\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=\-]{12,}', '$1 <已遮蔽>', $opt)
    $t = [regex]::Replace($t, 'eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]*', '<jwt已遮蔽>')
    # 網址或 Proxy 內嵌的帳號密碼（scheme://user:pass@host）
    $t = [regex]::Replace($t, '(://)[^/\s:@]+:[^/\s@]+@', '$1<已遮蔽>@')
    # 名稱含 token／secret／password／key 的欄位（JSON、環境變數、命令列）：整個值遮蔽
    $t = [regex]::Replace($t, '((?:token|secret|password|passwd|credential|api[_-]?key|authorization|cookie)[A-Za-z0-9_]*["'']?\s*[:=]\s*)("[^"]*"|''[^'']*''|[^\s"'',;}\]]+)', '$1"<已遮蔽>"', $opt)
    $t = [regex]::Replace($t, '[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}', '<email>')
    $t = [regex]::Replace($t, '\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b', '<uuid>')
    $tok = ''
    try { $tok = [string]$Script:Cfg.Remote.Token } catch { $tok = '' }
    if ($tok.Length -ge 4) { $t = $t.Replace($tok, '<token>') }
    if ($Level -eq 'Share') {
        $t = [regex]::Replace($t, '((?:session|cse)_)[A-Za-z0-9]{8,}', '$1<已遮蔽>')
        $t = [regex]::Replace($t, '([A-Za-z]:\\{1,2}Users\\{1,2})[^\\/\s"''<>|:*?]+', '$1<user>', $opt)
        $un = [string]$env:USERNAME
        if ($un.Length -ge 3) { $t = [regex]::Replace($t, '(?<=[\\/])' + [regex]::Escape($un) + '(?=[\\/"''\s]|$)', '<user>', $opt) }
        $pc = [string]$env:COMPUTERNAME
        if ($pc.Length -ge 3) { $t = [regex]::Replace($t, '(?<![A-Za-z0-9])' + [regex]::Escape($pc) + '(?![A-Za-z0-9])', '<pc>', $opt) }
    }
    return $t
}

function Add-ZipText {
    param($Zip, [string]$Name, [string]$Text)
    $entry = $Zip.CreateEntry($Name, [System.IO.Compression.CompressionLevel]::Optimal)
    $st = $entry.Open()
    try {
        $enc = New-Object System.Text.UTF8Encoding($true)
        $pre = $enc.GetPreamble()
        $body = $enc.GetBytes([string]$Text)
        $st.Write($pre, 0, $pre.Length)
        $st.Write($body, 0, $body.Length)
    }
    finally { $st.Dispose() }
}

function Format-EnvValue {
    param([string]$Name, [string]$Value)
    if ($Name -match 'BASE_URL|PROXY') {
        try {
            $u = New-Object System.Uri($Value)
            return "$($u.Scheme)://$($u.Host)"
        }
        catch { return "（長度 $($Value.Length)）" }
    }
    return "（已設定，長度 $($Value.Length)）"
}

function Get-DebugEnvText {
    $L = New-Object System.Collections.Generic.List[string]
    $os = $null
    try { $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop } catch { $os = $null }
    if ($os) { $L.Add("作業系統：$($os.Caption)　版本 $($os.Version)　組建 $($os.BuildNumber)　$($os.OSArchitecture)　最後開機 $($os.LastBootUpTime)") }
    else { $L.Add("作業系統：$([Environment]::OSVersion.VersionString)") }
    $L.Add("PowerShell：$($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))　語言模式 $($ExecutionContext.SessionState.LanguageMode)　.NET CLR $([Environment]::Version)")
    $ci = [Globalization.CultureInfo]::CurrentCulture
    $L.Add("地區：$($ci.Name)　UI $([Globalization.CultureInfo]::CurrentUICulture.Name)　ANSI 碼頁 $($ci.TextInfo.ANSICodePage)　OEM 碼頁 $($ci.TextInfo.OEMCodePage)")
    $L.Add("時區：$([TimeZoneInfo]::Local.Id)　現在 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')")
    $isAdmin = $false
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $isAdmin = (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch { $isAdmin = $false }
    $L.Add("系統管理員身分：$isAdmin　工作階段 $env:SESSIONNAME")
    try { foreach ($e in @(Get-ExecutionPolicy -List)) { $L.Add("ExecutionPolicy $($e.Scope)：$($e.ExecutionPolicy)") } } catch { $L.Add('ExecutionPolicy：讀不到') }
    try {
        $uac = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name EnableLUA -ErrorAction Stop).EnableLUA
        $L.Add("UAC（EnableLUA）：$uac")
    }
    catch { $L.Add('UAC：讀不到') }
    $quser = Invoke-Exe -File (Join-Path $env:WINDIR 'System32\quser.exe') -TimeoutSec 15
    $qtext = (($quser.Out + "`n" + $quser.Err).Trim())
    if ($qtext) { $L.Add('登入的使用者工作階段：'); foreach ($ln in ($qtext -split "`r?`n")) { $L.Add('  ' + $ln.TrimEnd()) } }
    $L.Add('')
    $L.Add('== 電源 ==')
    $sl = Get-SleepTimeouts
    if ($sl) { $L.Add("睡眠（插電）：$(Format-SleepSec $sl.AcSec)　睡眠（電池）：$(Format-SleepSec $sl.DcSec)") } else { $L.Add('睡眠設定：讀不到') }
    $L.Add("有電池：$(Test-HasBattery)")
    $pa = Invoke-Exe -File (Join-Path $env:WINDIR 'System32\powercfg.exe') -Arguments @('/a') -TimeoutSec 20
    $L.Add('powercfg /a：')
    foreach ($ln in (($pa.Out + "`n" + $pa.Err).Trim() -split "`r?`n")) { $L.Add('  ' + $ln.TrimEnd()) }
    $L.Add('')
    $L.Add('== 網路 ==')
    $nh = Invoke-Exe -File (Join-Path $env:WINDIR 'System32\netsh.exe') -Arguments @('winhttp', 'show', 'proxy') -TimeoutSec 15
    $L.Add('WinHTTP Proxy：' + (($nh.Out + ' ' + $nh.Err) -replace '\s+', ' ').Trim())
    try {
        $ie = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
        $L.Add("使用者 Proxy：啟用=$($ie.ProxyEnable)　伺服器=$($ie.ProxyServer)　自動設定=$($ie.AutoConfigURL)")
    }
    catch { $L.Add('使用者 Proxy：讀不到') }
    $L.Add('')
    $L.Add('== 環境變數（只列名稱與大小，不列內容；網址類只列主機）==')
    $pat = '^(ANTHROPIC_|CLAUDE_|DISABLE_|DO_NOT_TRACK|HTTPS?_PROXY|NO_PROXY|ALL_PROXY|NODE_|SSL_CERT|REQUESTS_CA)'
    foreach ($scope in @('Process', 'User', 'Machine')) {
        $vars = $null
        try { $vars = [Environment]::GetEnvironmentVariables($scope) } catch { $vars = $null }
        if (-not $vars) { continue }
        foreach ($k in @($vars.Keys | Sort-Object)) {
            if ([string]$k -match $pat) { $L.Add("  [$scope] $k $(Format-EnvValue ([string]$k) ([string]$vars[$k]))") }
        }
    }
    $L.Add('')
    $L.Add('== 資安軟體 ==')
    try {
        foreach ($av in @(Get-CimInstance -Namespace 'root\SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop)) { $L.Add("防毒軟體：$($av.displayName)") }
    }
    catch { $L.Add('防毒軟體：讀不到（伺服器版或權限不足）') }
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        $L.Add("Windows 安全性：即時防護 $($mp.RealTimeProtectionEnabled)　病毒碼更新 $($mp.AntivirusSignatureLastUpdated)")
        foreach ($d in @(Get-MpThreatDetection -ErrorAction Stop | Where-Object { ($_.Resources -join ' ') -match 'ClaudeGuard|hiddenrun' } | Select-Object -First 5)) {
            $L.Add("  偵測紀錄：$($d.InitialDetectionTime)　$($d.Resources -join '; ')")
        }
    }
    catch { $L.Add('Windows 安全性：讀不到') }
    return ($L -join "`r`n")
}

# 連線測試（會真的連網，所以獨立成一個函式，測試時可以替換）
function Get-DebugNetText {
    $L = New-Object System.Collections.Generic.List[string]
    foreach ($h in @('api.anthropic.com', 'claude.ai')) {
        $okConn = $false
        $ms = 0
        $err = ''
        $c = $null
        try {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $c = New-Object Net.Sockets.TcpClient
            $iar = $c.BeginConnect($h, 443, $null, $null)
            $okConn = $iar.AsyncWaitHandle.WaitOne(8000)
            if ($okConn) { $c.EndConnect($iar) }
            $ms = $sw.ElapsedMilliseconds
        }
        catch { $err = $_.Exception.Message; $okConn = $false }
        finally { if ($c) { $c.Close() } }
        if ($okConn) { $L.Add("連線 ${h}:443　成功（$ms ms）") }
        elseif ($err) { $L.Add("連線 ${h}:443　失敗：$err") }
        else { $L.Add("連線 ${h}:443　逾時（8 秒）") }
    }
    return ($L -join "`r`n")
}

function Get-DebugEventText {
    $L = New-Object System.Collections.Generic.List[string]
    $since = (Get-Date).AddDays(-3)
    $L.Add("== 應用程式錯誤（claude／hiddenrun 相關，近 3 天）==")
    try {
        $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $since } -MaxEvents 3000 -ErrorAction Stop |
                Where-Object { $_.ProviderName -in @('Application Error', 'Application Hang', 'Windows Error Reporting', '.NET Runtime') -and $_.Message -match 'claude|hiddenrun|ClaudeGuard' } |
                Select-Object -First 20)
        if ($ev.Count -eq 0) { $L.Add('（沒有）') }
        foreach ($e in $ev) {
            $first = (([string]$e.Message) -split "`r?`n" | Select-Object -First 6) -join ' / '
            if ($first.Length -gt 300) { $first = $first.Substring(0, 300) + '…' }
            $L.Add("$($e.TimeCreated.ToString('MM-dd HH:mm:ss'))　$($e.ProviderName) #$($e.Id)　$first")
        }
    }
    catch { $L.Add("（讀取失敗或沒有事件：$($_.Exception.Message)）") }
    $L.Add('')
    $L.Add('== 睡眠／喚醒／非預期重開機（近 3 天）==')
    try {
        $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = @('Microsoft-Windows-Kernel-Power', 'Microsoft-Windows-Power-Troubleshooter'); StartTime = $since } -MaxEvents 400 -ErrorAction Stop |
                Where-Object { $_.Id -in @(1, 41, 42, 107, 506, 507) } | Select-Object -First 40)
        if ($ev.Count -eq 0) { $L.Add('（沒有）') }
        foreach ($e in $ev) {
            $first = (([string]$e.Message) -split "`r?`n" | Select-Object -First 3) -join ' / '
            if ($first.Length -gt 200) { $first = $first.Substring(0, 200) + '…' }
            $L.Add("$($e.TimeCreated.ToString('MM-dd HH:mm:ss'))　#$($e.Id)　$first")
        }
    }
    catch { $L.Add("（讀取失敗或沒有事件：$($_.Exception.Message)）") }
    $L.Add('')
    $L.Add('== 工作排程器歷程（ClaudeGuard 相關）==')
    try {
        $log = Get-WinEvent -ListLog 'Microsoft-Windows-TaskScheduler/Operational' -ErrorAction Stop
        if (-not $log.IsEnabled) { $L.Add('（工作排程器的「歷程記錄」沒有開啟；要看每次觸發的結果，在工作排程器按「啟用所有工作歷程記錄」）') }
        else {
            $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-TaskScheduler/Operational'; StartTime = $since } -MaxEvents 3000 -ErrorAction Stop |
                    Where-Object { $_.Message -match 'ClaudeGuard' } | Select-Object -First 40)
            if ($ev.Count -eq 0) { $L.Add('（沒有）') }
            foreach ($e in $ev) {
                $first = (([string]$e.Message) -split "`r?`n" | Select-Object -First 2) -join ' / '
                if ($first.Length -gt 220) { $first = $first.Substring(0, 220) + '…' }
                $L.Add("$($e.TimeCreated.ToString('MM-dd HH:mm:ss'))　#$($e.Id)　$first")
            }
        }
    }
    catch { $L.Add("（讀取失敗：$($_.Exception.Message)）") }
    return ($L -join "`r`n")
}

# 檔案清單（只有名稱、大小、時間；不讀內容）
function Get-DebugFilesText {
    $L = New-Object System.Collections.Generic.List[string]
    $root = [string]$Script:P.Home
    $L.Add("== $root（含子資料夾）==")
    $n = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue)) {
        $n++
        if ($n -gt 600) { $L.Add('…（超過 600 筆，略）'); break }
        $rel = $f.FullName.Substring($root.Length).TrimStart('\')
        if ($f.PSIsContainer) { $L.Add("[資料夾] $rel") }
        else { $L.Add(('{0,12:N0}  {1:yyyy-MM-dd HH:mm:ss}  {2}' -f $f.Length, $f.LastWriteTime, $rel)) }
    }
    foreach ($d in @((Join-Path $env:APPDATA 'Claude'), (Join-Path $env:USERPROFILE '.claude'))) {
        $L.Add('')
        $L.Add("== $d（只列第一層，不讀內容）==")
        if (-not (Test-Path -LiteralPath $d)) { $L.Add('（不存在）'); continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue | Select-Object -First 120)) {
            if ($f.PSIsContainer) { $L.Add("[資料夾] $($f.Name)　$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))") }
            else { $L.Add(('{0,12:N0}  {1:yyyy-MM-dd HH:mm:ss}  {2}' -f $f.Length, $f.LastWriteTime, $f.Name)) }
        }
    }
    return ($L -join "`r`n")
}

# Claude 設定檔：只列是否存在／大小／是否為完整 JSON／頂層鍵名（不列任何值）
function Get-DebugClaudeFilesText {
    $L = New-Object System.Collections.Generic.List[string]
    $targets = @(
        @{ Name = '~/.claude.json'; Path = (Join-Path $env:USERPROFILE '.claude.json') },
        @{ Name = '~/.claude/settings.json'; Path = (Get-ClaudeSettingsPath) },
        @{ Name = 'Desktop 設定檔'; Path = (Get-DesktopConfigPath) }
    )
    foreach ($t in $targets) {
        $L.Add("[$($t.Name)]")
        if (-not (Test-Path -LiteralPath $t.Path)) { $L.Add('  不存在'); continue }
        $fi = Get-Item -LiteralPath $t.Path -Force
        $v = Test-JsonFileValid $t.Path
        $L.Add("  大小 $($fi.Length) 位元組　修改 $($fi.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))　狀態 $($v.state)　$($v.detail)")
        if ($v.state -eq 'ok' -and $fi.Length -le 2MB) {
            try {
                $rt = Read-TextShared $t.Path 2
                $j = ConvertFrom-Json -InputObject $rt.Text -ErrorAction Stop
                if ($j -is [System.Management.Automation.PSCustomObject]) {
                    $L.Add('  頂層鍵：' + ((@($j.PSObject.Properties | ForEach-Object { $_.Name }) | Sort-Object) -join ', '))
                }
            }
            catch { $L.Add("  （無法列出鍵名：$($_.Exception.Message)）") }
        }
    }
    $f = Get-ClaudeSettingsFacts (Get-ClaudeSettingsPath)
    $L.Add('')
    $L.Add("settings.json 與 RC 有關的項目：env 變數名稱 = $(@($f.EnvNames) -join ', ')；apiKeyHelper = $($f.ApiKeyHelper)；disableRemoteControl = $($f.DisableRc)；禁用免核准 = $($f.DisableBypass)；$Script:ClaudeBypassKey = $(Get-ClaudeSettingBool $Script:ClaudeBypassKey)")
    $bk = Get-ConfigBackupDir
    $L.Add('')
    $L.Add("ClaudeGuard 保存的完好備份（$bk）：")
    foreach ($b in @(Get-ChildItem -LiteralPath $bk -Force -ErrorAction SilentlyContinue)) { $L.Add(('  {0,12:N0}  {1:yyyy-MM-dd HH:mm:ss}  {2}' -f $b.Length, $b.LastWriteTime, $b.Name)) }
    return ($L -join "`r`n")
}

function Get-DebugProcText {
    $L = New-Object System.Collections.Generic.List[string]
    $snap = Get-ProcSnapshot
    $n = 0
    foreach ($p in @($snap.Values | Sort-Object Pid)) {
        $hit = ([string]$p.Name -match '^(claude|hiddenrun|cowork|squirrel|ClaudeSetup)') -or ([string]$p.Path -match 'AnthropicClaude|\\Claude\\|\\\.local\\bin\\|ClaudeGuard') -or ([string]$p.Cmd -match 'remote-control|ClaudeGuard')
        if (-not $hit) { continue }
        $n++
        $pn = ''
        if ($snap.ContainsKey([int]$p.Ppid)) { $pn = [string]$snap[[int]$p.Ppid].Name }
        $created = '-'
        if ($p.Created) { try { $created = ([datetime]$p.Created).ToString('MM-dd HH:mm:ss') } catch { $created = '-' } }
        $cmd = [string]$p.Cmd
        if ($cmd.Length -gt 500) { $cmd = $cmd.Substring(0, 500) + '…' }
        $L.Add("pid $($p.Pid)　父 $($p.Ppid)($pn)　$($p.Name)　啟動 $created")
        $L.Add("    路徑 $($p.Path)")
        if ($cmd) { $L.Add("    命令列 $cmd") }
    }
    if ($n -eq 0) { $L.Add('（沒有相關程序在執行）') }
    $conns = Get-NetConnPids
    $withConn = @($snap.Values | Where-Object { $conns.ContainsKey([int]$_.Pid) -and ([string]$_.Name -match '^(claude|hiddenrun|cowork)') } | ForEach-Object { "$($_.Pid):$($_.Name)" })
    $L.Add('')
    $L.Add('有對外連線的相關程序：' + ($withConn -join ' '))
    return ($L -join "`r`n")
}

function Get-BundleEntryText {
    param([hashtable]$E)
    switch ([string]$E.Kind) {
        'text' { return (@(& $E.Make) -join "`r`n") }
        'tail' {
            if (-not (Test-Path -LiteralPath $E.Path)) { return '（檔案不存在）' }
            return (Get-FileTailText -Path $E.Path -MaxBytes ([int]$E.Max))
        }
        'file' {
            $t = Read-TextShared $E.Path 30
            if ($null -eq $t) { return '（檔案不存在）' }
            return $t.Text
        }
        'task' { return [string](Export-ScheduledTask -TaskName ([string]$E.TaskName) -ErrorAction Stop) }
        default { return '' }
    }
}

# 打包除錯資料到 logs\debug-時間.zip（保留最近 5 份）。所有文字都經過 Protect-Text（Share）
function Invoke-DebugBundle {
    Add-Type -AssemblyName System.IO.Compression
    $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
    $final = Join-Path $Script:P.Logs "debug-$ts.zip"
    $tmp = $final + '.tmp'
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    $entries = New-Object System.Collections.Generic.List[hashtable]
    [void]$entries.Add(@{ Name = 'check.txt'; Kind = 'text'; Make = { Format-CheckText -Items (Get-GuardCheckItems) -Title '檢查報告（除錯包）' } })
    [void]$entries.Add(@{ Name = 'status.txt'; Kind = 'file'; Path = (Join-Path $Script:P.Logs 'status.txt') })
    [void]$entries.Add(@{ Name = 'diag.txt'; Kind = 'text'; Make = { Get-DiagText -WithDoctor } })
    [void]$entries.Add(@{ Name = 'environment.txt'; Kind = 'text'; Make = { Get-DebugEnvText } })
    [void]$entries.Add(@{ Name = 'network.txt'; Kind = 'text'; Make = { Get-DebugNetText } })
    [void]$entries.Add(@{ Name = 'eventlog.txt'; Kind = 'text'; Make = { Get-DebugEventText } })
    [void]$entries.Add(@{ Name = 'processes.txt'; Kind = 'text'; Make = { Get-DebugProcText } })
    [void]$entries.Add(@{ Name = 'claude-files.txt'; Kind = 'text'; Make = { Get-DebugClaudeFilesText } })
    [void]$entries.Add(@{ Name = 'files.txt'; Kind = 'text'; Make = { Get-DebugFilesText } })
    [void]$entries.Add(@{ Name = 'state.json.txt'; Kind = 'file'; Path = $Script:P.State })
    [void]$entries.Add(@{ Name = 'guard.json.txt'; Kind = 'file'; Path = $Script:P.Config })
    [void]$entries.Add(@{ Name = 'guard.log.txt'; Kind = 'tail'; Path = $Script:LogFile; Max = 1572864 })
    [void]$entries.Add(@{ Name = 'guard.log.1.txt'; Kind = 'tail'; Path = ($Script:LogFile + '.1'); Max = 524288 })
    foreach ($srv in @(Get-RcServers)) {
        $p = Get-RcPaths $srv
        $n = [string]$srv.Name
        [void]$entries.Add(@{ Name = "rc-$n.out.log.txt"; Kind = 'tail'; Path = $p.Out; Max = 262144 })
        [void]$entries.Add(@{ Name = "rc-$n.debug.log.txt"; Kind = 'tail'; Path = $p.Debug; Max = 786432 })
        [void]$entries.Add(@{ Name = "rc-$n.first.debug.log.txt"; Kind = 'tail'; Path = (Join-Path $Script:P.RcDir ($n + '.first.debug.log')); Max = 262144 })
        [void]$entries.Add(@{ Name = "rc-$n.spec.json.txt"; Kind = 'file'; Path = $p.Spec })
        [void]$entries.Add(@{ Name = "rc-$n.run.txt"; Kind = 'file'; Path = $p.Run })
    }
    $inst = $null
    try { $inst = Get-DesktopInstall } catch { $inst = $null }
    if ($inst) {
        $dl = Get-DesktopLogPath $inst
        if ($dl) { [void]$entries.Add(@{ Name = 'desktop-main.log.txt'; Kind = 'tail'; Path = $dl; Max = 524288 }) }
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $Script:P.Logs -Filter 'install-*.txt' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 2)) {
        [void]$entries.Add(@{ Name = $f.Name; Kind = 'tail'; Path = $f.FullName; Max = 262144 })
    }
    foreach ($t in @(Get-ScheduledTask -TaskName 'ClaudeGuard-*' -ErrorAction SilentlyContinue)) {
        $tn = [string]$t.TaskName
        [void]$entries.Add(@{ Name = "task-$tn.xml.txt"; Kind = 'task'; TaskName = $tn })
    }

    $debugState = 'off'
    if (Test-DebugActive) { $debugState = "on（到 $(Format-Ts $Script:State.guard.debugUntil 'HH:mm')）" }
    $listing = New-Object System.Collections.Generic.List[string]
    $fs = $null
    $zip = $null
    try {
        $fs = [IO.File]::Open($tmp, [IO.FileMode]::Create, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create, $false)
        foreach ($e in $entries) {
            $text = ''
            try { $text = Get-BundleEntryText $e }
            catch { $text = "（收集失敗：$($_.Exception.Message)）"; Write-GuardLog -Level WARN -Msg "除錯包項目 $($e.Name) 收集失敗：$($_.Exception.Message)" }
            if ($null -eq $text) { $text = '' }
            Add-ZipText -Zip $zip -Name ([string]$e.Name) -Text (Protect-Text -Text ([string]$text) -Level Share)
            [void]$listing.Add([string]$e.Name)
            Write-Ui ("  + {0}" -f $e.Name) DarkGray
        }
        $readme = @(
            "ClaudeGuard 除錯包　v$Script:GuardVersion　$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
            "DEBUG 記錄：$debugState",
            '',
            '內容：',
            '  check.txt            逐項檢查結果（PASS／WARN／FAIL 與建議）',
            '  status.txt           守護程式的狀態檔',
            '  diag.txt             Desktop／CLI／排程／RC 的診斷（含 claude doctor）',
            '  environment.txt      作業系統、PowerShell、電源、Proxy、環境變數名稱、資安軟體',
            '  network.txt          對 api.anthropic.com／claude.ai 的 443 連線測試',
            '  eventlog.txt        claude 當機紀錄、睡眠／喚醒、工作排程器歷程',
            '  processes.txt        與 Claude／ClaudeGuard 有關的程序',
            '  claude-files.txt     Claude 設定檔的存在、大小、是否為完整 JSON、頂層鍵名（不含任何值）',
            '  files.txt            檔案清單（名稱、大小、時間）',
            '  state.json.txt, guard.json.txt, guard.log*.txt, rc-*.txt, desktop-main.log.txt, task-*.xml.txt',
            '',
            '已遮蔽：email、token／密碼／金鑰欄位、Bearer／sk-ant 憑證、會話網址與 ID、UUID、路徑中的使用者名稱、電腦名稱、Proxy 帳密。',
            '不包含：~/.claude.json、~/.claude/settings.json、Claude Desktop 設定檔的內容；對話紀錄（*.jsonl）；登入憑證。',
            '',
            '收集的項目：'
        ) + @($listing | ForEach-Object { '  ' + $_ })
        Add-ZipText -Zip $zip -Name 'README.txt' -Text (Protect-Text -Text ($readme -join "`r`n") -Level Share)
    }
    finally {
        if ($zip) { $zip.Dispose() }
        if ($fs) { $fs.Dispose() }
    }
    Move-Item -LiteralPath $tmp -Destination $final -Force
    Get-ChildItem -LiteralPath $Script:P.Logs -Filter 'debug-*.zip' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -Skip 5 | Remove-Item -Force -ErrorAction SilentlyContinue
    Write-GuardLog -Level ACT -Msg "已產生除錯包：$final（$([int]((Get-Item -LiteralPath $final).Length / 1KB)) KB）"
    return $final
}

# 讓 DEBUG 記錄開起來；直接改 state.json 可能和執行中的守護互相覆蓋，所以取得鎖才寫，拿不到就把 debug-on 指令丟進 inbox
function Enable-DebugSafely {
    if (Test-DebugActive) { return 'already' }
    $m = Enter-GuardMutex -WaitSec 5
    if ($m) {
        try {
            Import-State
            [void](Set-DebugMode -On $true)
            Save-State
        }
        finally { Exit-GuardMutex $m }
        return 'on'
    }
    try {
        $nm = 'debug-on'
        $tok = [string]$Script:Cfg.Remote.Token
        if ($tok) { $nm += '@' + $tok }
        New-Item -ItemType File -Path (Join-Path $Script:P.Inbox $nm) -Force | Out-Null
        return 'queued'
    }
    catch { return 'failed' }
}

#endregion

#region ── 主流程 ──────────────────────────────────────────────────────────

function Invoke-GuardLoop {
    param([string]$Reason)
    $start = Get-UnixNow
    $deadline = $start + [int]$Script:Cfg.LoopMaxMin * 60
    $Script:State.lastRun = @{ at = $start; mode = $Reason }

    $cmds = @(Get-InboxCommands)
    if ($Command) {
        $pc = ConvertFrom-CommandName $Command
        if ($pc) { $cmds = @(, $pc) + $cmds } else { Write-GuardLog -Level WARN -Msg "不認得的指令：$Command" }
    }
    foreach ($c in $cmds) { Invoke-GuardCommand $c }
    if ($Script:State.guard.paused) { Write-GuardLog -Level INFO -Msg '守護已暫停，只更新狀態'; return }
    if ($Reason -in @('Event', 'Crash', 'Check')) { $Script:State.desktop.softOff = $false; $Script:Incident = $true }

    $okStreak = 0
    while ($true) {
        $Script:ConnCache = $null
        $snap = Get-ProcSnapshot
        $dr = @{ Healthy = $true; WaitSec = 0 }
        $rr = @{ Healthy = $true; WaitSec = 0 }
        try { $dr = Step-Desktop -Snap $snap -Reason $Reason }
        catch { Write-GuardLog -Level ERROR -Msg "Desktop 檢查錯誤：$($_.Exception.Message)`n$($_.ScriptStackTrace)"; $dr = @{ Healthy = $false; WaitSec = 60 } }
        try { $rr = Step-Rc -Snap $snap -Reason $Reason }
        catch { Write-GuardLog -Level ERROR -Msg "RC 檢查錯誤：$($_.Exception.Message)`n$($_.ScriptStackTrace)"; $rr = @{ Healthy = $false; WaitSec = 60 } }
        $Script:ForceProbe = $false
        Save-State
        Write-Status
        Write-GuardDebug "迴圈：原因=$Reason 處理中=$Script:Incident Desktop(健康=$($dr.Healthy) 等待=$($dr.WaitSec) 階段=$($Script:State.desktop.phase)) RC(健康=$($rr.Healthy) 等待=$($rr.WaitSec)) 連續通過=$okStreak"
        if ($Script:LoopHook) { try { & $Script:LoopHook } catch { Write-GuardLog -Level WARN -Msg "進度顯示失敗：$($_.Exception.Message)" } }
        $wait = 20
        if ($dr.Healthy -and $rr.Healthy) {
            if (-not $Script:Incident) { break }
            $okStreak++
            if ($okStreak -ge 2) { Add-GuardEvent '恢復正常（連續兩輪檢查通過）'; break }
        }
        else {
            $Script:Incident = $true
            $okStreak = 0
            $cands = @(@($dr.WaitSec, $rr.WaitSec) | Where-Object { [int]$_ -gt 0 })
            if ($cands.Count -gt 0) { $wait = [int]($cands | Measure-Object -Minimum).Minimum }
            $wait = [Math]::Max(10, [Math]::Min(300, $wait))
        }
        if ((Get-UnixNow) -ge $deadline) { Write-GuardLog -Level WARN -Msg '本輪處理時間已達上限，交給下一次巡檢'; break }
        if (Wait-WithInbox -Seconds $wait) { Write-GuardLog -Level INFO -Msg '收到暫停'; break }
    }
}

function Remove-StaleHelperCopies {
    foreach ($f in @(Get-ChildItem -LiteralPath $Script:P.Home -Filter 'hiddenrun.old-*.exe' -ErrorAction SilentlyContinue)) {
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop } catch { }
    }
}

#endregion

if ($Mode -eq 'Lib') { return }

Initialize-Guard
Import-State
$Script:Mode = $Mode

switch ($Mode) {
    'Status' {
        Write-Status
        Get-Content -LiteralPath (Join-Path $Script:P.Logs 'status.txt') -Encoding UTF8
        exit 0
    }
    'Diag' {
        $path = Invoke-Diag
        Write-Host "診斷報告：$path"
        exit 0
    }
    'Setup' {
        switch ($Command) {
            'firstrun' {
                $fr = Invoke-FirstRun
                [void](Invoke-WithStateLock {
                        foreach ($n in @($fr.done)) { $ss = Get-SubDict $Script:State.rc $n; $ss.problem = $null }
                    })
                Start-GuardNow
            }
            'start' { Start-GuardNow }
            default {
                $failed = Register-GuardTasks
                if ($failed -gt 0) { exit 2 }
            }
        }
        exit 0
    }
    'Check' {
        $cr = Invoke-GuardCheck -Fix:$Fix -WaitMin $WaitMin
        exit $cr.Exit
    }
    'Debug' {
        Write-Ui ''
        Write-Ui '══ ClaudeGuard 除錯包 ══' Cyan
        Write-Ui '收集中（約 1～3 分鐘，含 claude doctor）…'
        $en = Enable-DebugSafely
        $zip = Invoke-DebugBundle
        Write-Ui ''
        Write-Ui "除錯包：$zip" Green
        if ($en -eq 'on' -or $en -eq 'queued') { Write-Ui "已順便開啟 DEBUG 記錄 $($Script:DebugDefaultMin) 分鐘：若問題重現，請再執行一次 Debug-ClaudeGuard.cmd，新的包會有更詳細的過程。" }
        Write-Ui '包內的 email、token、會話網址、使用者名稱都已遮蔽；不含 Claude 設定檔內容與對話紀錄。'
        if ($Script:Console) { try { Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList ('/select,"{0}"' -f $zip) } catch { Write-GuardLog -Level WARN -Msg "無法開啟檔案總管：$($_.Exception.Message)" } }
        exit 0
    }
}

$mutex = New-Object System.Threading.Mutex($false, 'Local\ClaudeGuard-Main')
$owned = $false
try { $owned = $mutex.WaitOne(0) }
catch [System.Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) {
    if ($Mode -eq 'Cmd' -and $Command) {
        # 主迴圈正在跑：把指令放進 inbox，讓它在 10 秒內接手
        try { New-Item -ItemType File -Path (Join-Path $Script:P.Inbox $Command) -Force | Out-Null } catch { }
    }
    Write-GuardLog -Level INFO -Msg '另一個 ClaudeGuard 正在處理，本次結束'
    exit 0
}
try {
    Remove-StaleHelperCopies
    Invoke-GuardLoop -Reason $Mode
}
catch {
    Write-GuardLog -Level ERROR -Msg "未預期錯誤：$($_.Exception.Message)`n$($_.ScriptStackTrace)"
}
finally {
    Save-State
    Write-Status
    try { $mutex.ReleaseMutex() } catch { }
    $mutex.Dispose()
}
exit 0
