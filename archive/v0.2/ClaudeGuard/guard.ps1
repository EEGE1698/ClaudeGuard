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
  Patrol | Event | Crash | Cmd | Probe | Diag | Status | Setup | Lib
.PARAMETER Command
  Cmd 模式下直接執行的指令（例如 pause、restart-rc、newproj-demo）；Setup 模式的子指令（firstrun、start、tasks）。
.PARAMETER GuardHome
  資料目錄，預設 %LOCALAPPDATA%\ClaudeGuard。
.PARAMETER DryRun
  只記錄會做什麼，不實際動作。

.NOTES
  版本 0.2.0。需 Windows PowerShell 5.1（Windows 10/11 內建）。
#>
[CmdletBinding()]
param(
    [ValidateSet('Patrol', 'Event', 'Crash', 'Cmd', 'Probe', 'Diag', 'Status', 'Setup', 'Lib')]
    [string]$Mode = 'Patrol',
    [string]$Command = '',
    [string]$GuardHome = '',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$Script:GuardVersion = '0.2.0'
$Script:Interactive = [Environment]::UserInteractive -and ($Host.Name -eq 'ConsoleHost') -and ($Mode -in @('Diag', 'Status', 'Setup', 'Probe'))
$Script:ForceProbe = ($Mode -eq 'Probe')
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
    'cliupdate', 'deep', 'deep-force', 'pause', 'resume', 'desktop-off', 'desktop-on', 'listproj')
$Script:CommandAliases = @{
    '重啟' = 'restart'; '重新啟動' = 'restart'; '暫停' = 'pause'; '恢復' = 'resume'; '狀態' = 'status'
    '測試' = 'probe'; '探測' = 'probe'; '診斷' = 'diag'; '更新' = 'update'; '強制重啟' = 'force'
}

# RC 伺服器輸出中「需要你處理」的訊息（重啟也沒用的類型）
$Script:RcFatal = @(
    @{ Re = 'Workspace not trusted|Trust .+\? \[y/N\]'; Code = 'trust'; Hint = '這個資料夾尚未信任：執行開始功能表「ClaudeGuard RC 首次設定」，或在該資料夾執行一次 claude 並選擇信任' }
    @{ Re = 'Enable Remote Control\?'; Code = 'consent'; Hint = '尚未同意 Remote Control：執行開始功能表「ClaudeGuard RC 首次設定」並回答 y' }
    @{ Re = 'must be logged in|requires a claude\.ai subscription|requires claude\.ai subscription auth|full-scope login token|could not verify the signed-in account|Unable to determine your organization'; Code = 'login'; Hint = '登入失效：在本機執行 claude auth login（選 claude.ai）' }
    @{ Re = "isn't enabled for this account|not yet enabled for your account"; Code = 'account'; Hint = '帳號未開放 Remote Control：執行 claude auth logout 再 claude auth login' }
    @{ Re = 'Trusted Devices for Remote Control|trusted-device check'; Code = 'trusted-device'; Hint = '需要受信任裝置驗證：在本機執行 claude 並 /login' }
    @{ Re = 'disabled by your organization|turned off by your organization'; Code = 'policy'; Hint = '組織政策關閉了 Remote Control' }
    @{ Re = 'requires feature-flag evaluation|only available when using Claude via api\.anthropic\.com'; Code = 'env'; Hint = '環境變數擋住 RC：檢查 ~/.claude/settings.json 的 env 區塊（DISABLE_GROWTHBOOK、ANTHROPIC_BASE_URL 等）' }
    @{ Re = 'Bypass permissions was requested at launch and ignored|skipDangerousModePermissionPrompt'; Code = 'bypass'; Hint = '免核准模式未生效：在 ~/.claude/settings.json 設定 "skipDangerousModePermissionPrompt": true（重跑 install.ps1 -AcceptBypass 可代設）' }
    @{ Re = 'unknown option|error: unknown|Unknown argument|not carried over to the sessions'; Code = 'args'; Hint = '目前 CLI 不支援某個參數：檢查 guard.json 的 Rc.ExtraArgs，或執行 cliupdate' }
)
$Script:RcUpdateNeededRegex = 'unexpected server response|is out of date|Run `?claude update'
# RC 伺服器的啟動方式，依序自動嘗試：
#   pipe       stdin 立即 EOF、輸出導向檔案（預設，等同服務管理員的 /dev/null）
#   pipe-keep  stdin 保持開啟（若 CLI 一讀到 EOF 就結束）
#   console    conhost --headless 給真正的主控台（若 CLI 需要終端機）；輸出不收集，改看 debug log
$Script:LaunchModes = @('pipe', 'pipe-keep', 'console')
$Script:SupervisorStartMarker = '=== [start]'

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

function Write-TextAtomic {
    param([string]$Path, [string]$Text, [switch]$Bom)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $enc = New-Object System.Text.UTF8Encoding($Bom.IsPresent)
    $tmp = $Path + '.tmp'
    [IO.File]::WriteAllText($tmp, $Text, $enc)
    if (Test-Path -LiteralPath $Path) {
        try { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
        catch { Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue; [IO.File]::Move($tmp, $Path) }
    }
    else { [IO.File]::Move($tmp, $Path) }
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
    try { [void]$p.Start() }
    catch { $res.Err = $_.Exception.Message; return $res }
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
    return $res
}

function Invoke-Helper {
    param([string[]]$Arguments, [int]$TimeoutSec = 60)
    if (-not (Test-Path -LiteralPath $Script:P.Helper)) { return -1 }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Script:P.Helper
    $psi.Arguments = ConvertTo-ArgString $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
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
        }
        Rc        = @{
            Enabled               = $true
            CliPath               = ''
            ProjectsRoot          = ''
            DefaultPermissionMode = 'bypassPermissions'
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
    $cliRoots = @((Join-Path $env:USERPROFILE '.local'), (Join-Path $env:APPDATA 'npm'), (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet'))
    $cands = New-Object System.Collections.ArrayList
    foreach ($p in $Snap.Values) {
        if ($p.Name -ne 'claude.exe') { continue }
        $path = [string]$p.Path
        if ($root) {
            if (-not $path -or -not $path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { continue }
        }
        else {
            $isCli = $false
            foreach ($c in $cliRoots) { if ($path -and $path.StartsWith($c, [StringComparison]::OrdinalIgnoreCase)) { $isCli = $true } }
            if ($isCli -or $p.Cmd -match 'remote-control|\s-p\s|--print') { continue }
        }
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
    $f = @{ Inst = $inst; Main = $found.Main; Pids = @(); Running = $false; Responding = $null; RunningVersion = ''; AgeSec = 0; Updater = $false }
    if ($found.Main) {
        $f.Running = $true
        $f.Pids = Get-Descendants -Snap $Snap -RootPid $found.Main.Pid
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
        if (-not $SkipIdle) { [void](Wait-Idle -Pids $Facts.Pids -Label 'Desktop' -IdleSec ([int]$Script:Cfg.Desktop.IdleSec)) }
        if (Test-DryRun "關閉 Desktop pid=$main（$Why）") { return }
        Write-GuardLog -Level ACT -Msg "關閉 Desktop pid=$main（$Why）"
        # 1. Restart Manager：與安裝程式更新時送出的「請關閉以便更新」相同，讓程式自己收尾
        if ($Script:Cfg.Desktop.UseRestartManager -and (Test-PidAlive $main)) {
            [void](Invoke-Helper -Arguments @('rmclose', [string]$main) -TimeoutSec 90)
            [void](Wait-PidsExit -Pids @($main) -Seconds 30)
        }
        # 2. 一般關窗
        if (Test-PidAlive $main) {
            try { [void](Get-Process -Id $main -ErrorAction Stop).CloseMainWindow() } catch { }
            [void](Wait-PidsExit -Pids @($main) -Seconds 20)
        }
        # 3. 模擬關機訊息（直接送給視窗）
        if (Test-PidAlive $main) {
            [void](Invoke-Helper -Arguments @('close', [string]$main, '--endsession') -TimeoutSec 30)
            [void](Wait-PidsExit -Pids @($main) -Seconds 20)
        }
        # 4. taskkill（不加 /F）
        if (Test-PidAlive $main) {
            Stop-PidTree -ProcId $main
            [void](Wait-PidsExit -Pids @($main) -Seconds 20)
        }
        # 5. 最後手段
        if (Test-PidAlive $main) {
            Write-GuardLog -Level WARN -Msg "Desktop 未回應關閉要求，強制結束 pid=$main"
            Stop-PidTree -ProcId $main -Force
        }
        [void](Wait-PidsExit -Pids $Facts.Pids -Seconds 15)
    }
    if ($Hard) {
        if (Test-DryRun '清除 Desktop 殘留程序與服務') { return }
        foreach ($id in @($Facts.Pids)) { Stop-PidTree -ProcId $id -Force }
        $snap = Get-ProcSnapshot
        $left = (Find-DesktopProcs -Snap $snap -Inst $Facts.Inst).All
        foreach ($p in @($left)) { Stop-PidTree -ProcId $p.Pid -Force }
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
        pendingReboot = (Get-PendingReboot)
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
            try { Move-Item -LiteralPath $base -Destination $dst -Force -ErrorAction Stop; Write-GuardLog -Level ACT -Msg "已重設 app 資料（移至 $dst）" }
            catch { Write-GuardLog -Level WARN -Msg "重設 app 資料失敗：$($_.Exception.Message)" }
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
    return , $r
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
        if ($d.softOff -and $Reason -notin @('Event', 'Crash')) { $d.summary = '你已手動關閉（推斷）'; return $res }
        $recentSuspect = ($now - [int64]$d.updateSuspectAt) -lt [int]$cfgD.UpdateGraceMin * 60
        if ($cfgD.InferManualQuit -and $sig.CleanQuit -and -not $recentSuspect -and $Reason -notin @('Event', 'Crash')) {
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

function Register-RcTask {
    param([hashtable]$Srv)
    $p = Get-RcPaths $Srv
    $user = Get-TaskUser
    $action = New-ScheduledTaskAction -Execute $Script:P.Helper -Argument (ConvertTo-ArgString @('exec', '--spec', $p.Spec)) -WorkingDirectory $Script:P.Home
    $trig = New-ScheduledTaskTrigger -AtLogOn -User $user
    $trig.Delay = 'PT30S'
    $prin = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $set = New-GuardSettings -Limit ([TimeSpan]::Zero) -RestartCount 999
    Register-ScheduledTask -TaskName $p.Task -TaskPath '\' -Action $action -Trigger $trig -Principal $prin -Settings $set `
        -Description "ClaudeGuard：Remote Control 伺服器 $($Srv.Name)（$($Srv.Dir)）" -Force | Out-Null
    Write-GuardLog -Level ACT -Msg "已註冊排程工作 $($p.Task)"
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
    if ([int]$run.pid -gt 0 -and (Test-PidAlive ([int]$run.pid))) { [void](Wait-PidsExit -Pids @([int]$run.pid) -Seconds 40) }
    if ([int]$run.pid -gt 0 -and (Test-PidAlive ([int]$run.pid))) { Stop-PidTree -ProcId ([int]$run.pid) -Force }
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
    if ($child -gt 0 -and (Test-PidAlive $child)) {
        # 先送 Ctrl+C：伺服器正常結束，會話不封存，同目錄重啟即可接回（官方：約 4 小時內）
        [void](Invoke-Helper -Arguments @('ctrlc', [string]$child, '--wait', '20') -TimeoutSec 30)
        if (Test-PidAlive $child) { Stop-PidTree -ProcId $child -Force }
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
    $msg = "[ClaudeGuard 連線測試 $nonce] 這是自動化的 Remote Control 端對端測試。請只做一件事：把字串 $nonce 原樣寫入檔案 $($p.Pong)（覆寫，不要加其他內容），完成後只回覆 OK。不要做其他動作，也不要修改其他檔案。"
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
    #   2. 回覆檔出現測試碼：會話也執行了工具（完整來回）
    # 只要求 1，是為了在非免核准模式（寫檔可能要核准）下也不會誤判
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
            $until = [Math]::Min($until, $deliveredAt + 45)   # 已送達：再等一下回覆檔即可
        }
    }
    if ($deliveredAt -gt 0) {
        $res.ok = $true
        $res.why = "訊息已送達本機會話（$($deliveredAt - $now) 秒），未收到檔案回覆"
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
    $L.Add('最近事件：')
    foreach ($ev in @(Get-Val $Script:State 'events' @()) | Select-Object -Last 10) { $L.Add("  $(Format-Ts $ev.at)  $($ev.msg)") }
    $L.Add('')
    $L.Add('指令：在 inbox 建立同名檔案或資料夾 → status / probe / restart / restart-rc / restart-desktop / force / update / cliupdate / deep / pause / resume / desktop-off / desktop-on / rc-off-名稱 / rc-on-名稱 / newproj-名稱 / stopproj-名稱 / diag')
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

function Invoke-Diag {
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
    $L.Add('待重開機：' + ((Get-PendingReboot) -join ', '))
    $L.Add("磁碟剩餘：$(Get-FreeGB $env:LOCALAPPDATA) GB")
    $L.Add("`r`n== Desktop main.log（尾端）==")
    $L.Add((Get-FileTail -Path (Get-DesktopLogPath $f.Inst) -Lines 40))
    $cli = Get-Cli -Refresh
    $L.Add("`r`n== Claude Code CLI ==")
    $L.Add("路徑：$cli（$($Script:State.cli.kind)）　版本：$(Get-DiskCliVersion -Force)")
    if ($cli) {
        $a = Get-AuthStatus $cli
        $L.Add("登入：ok=$($a.ok) method=$($a.method)")
        $doc = Invoke-Exe -File $cli -Arguments @('doctor') -TimeoutSec 120 -CleanEnv
        $L.Add('claude doctor：')
        $L.Add(($doc.Out + "`r`n" + $doc.Err).Trim())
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
    $path = Join-Path $Script:P.Logs ('diag-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
    Write-TextAtomic -Path $path -Text ($L -join "`r`n") -Bom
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

    # 巡檢：每 20 分鐘
    $t1 = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) -RepetitionInterval (New-TimeSpan -Minutes 20)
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
    $t4 = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) -RepetitionInterval (New-TimeSpan -Minutes 1)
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

function Invoke-FirstRun {
    $cli = Get-Cli -Refresh
    if (-not $cli) { Write-Host '找不到 Claude Code CLI。請先執行：irm https://claude.ai/install.ps1 | iex，然後 claude auth login'; return }
    foreach ($srv in (Get-RcServers)) {
        if (-not $srv.Enabled) { continue }
        $p = Get-RcPaths $srv
        # 先停掉守護中的同一台伺服器，避免同資料夾兩個伺服器
        New-Item -ItemType File -Path $p.Stop -Force | Out-Null
        $run = Read-RunFile $p.Run
        if ([int]$run.pid -gt 0) { [void](Wait-PidsExit -Pids @([int]$run.pid) -Seconds 40) }
        if (-not (Test-Path -LiteralPath $srv.Dir)) { New-Item -ItemType Directory -Path $srv.Dir -Force | Out-Null }
        $argList = @('remote-control', '--name', $srv.Title)
        $mode = [string]$srv.PermissionMode
        if (-not $mode) { $mode = [string]$Script:Cfg.Rc.DefaultPermissionMode }
        if ($mode) { $argList += @('--permission-mode', $mode) }
        Write-Host ''
        Write-Host "=== RC 首次設定：$($srv.Name)（$($srv.Dir)）==="
        Write-Host '新視窗會出現 Claude 的確認問題：' -NoNewline
        Write-Host '「Enable Remote Control?」回答 y；「Trust ...?」回答 y。' -ForegroundColor Yellow
        Write-Host '看到會話網址後，在那個視窗按 Ctrl+C 結束，再回到這裡。'
        $proc = Start-Process -FilePath $cli -ArgumentList (ConvertTo-ArgString $argList) -WorkingDirectory $srv.Dir -PassThru
        $proc.WaitForExit()
        Remove-Item -LiteralPath $p.Stop -Force -ErrorAction SilentlyContinue
        $s = Get-SubDict $Script:State.rc $srv.Name
        $s.problem = $null
    }
    Write-Host ''
    Write-Host '首次設定完成，交回守護程式啟動 RC 伺服器。'
    Start-GuardNow
}

function Start-GuardNow {
    foreach ($srv in (Get-RcServers)) {
        if (-not $srv.Enabled) { continue }
        $p = Get-RcPaths $srv
        if (-not (Get-Val (Get-Val $Script:State.rc $srv.Name @{}) 'off' $false)) {
            Remove-Item -LiteralPath $p.Stop -Force -ErrorAction SilentlyContinue
            try { Start-RcTask -Srv $srv } catch { Write-GuardLog -Level ERROR -Msg "啟動 RC $($srv.Name) 失敗：$($_.Exception.Message)" }
        }
    }
    Start-ScheduledTask -TaskName 'ClaudeGuard-Patrol' -ErrorAction SilentlyContinue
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
    if ($Reason -in @('Event', 'Crash')) { $Script:State.desktop.softOff = $false; $Script:Incident = $true }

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
            'firstrun' { Invoke-FirstRun; Save-State }
            'start' { Start-GuardNow; Save-State }
            default {
                $failed = Register-GuardTasks
                Save-State
                Write-Status
                if ($failed -gt 0) { exit 2 }
            }
        }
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
