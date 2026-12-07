#Requires -Version 5.1
<#
  guard.tests.ps1 - ClaudeGuard 單元測試
  不需要 Windows：Windows 專屬呼叫（排程、程序、網路、安裝）都以假函式取代，只驗證判斷邏輯。
  用法：pwsh -File tests/guard.tests.ps1      （Windows：powershell -ExecutionPolicy Bypass -File tests\guard.tests.ps1）
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$Script:Pass = 0
$Script:Fail = 0

function Assert-True {
    param($Cond, [string]$Name)
    if ($Cond) { $Script:Pass++ } else { $Script:Fail++; Write-Host "FAIL: $Name" -ForegroundColor Red }
}
function Assert-Eq {
    param($Actual, $Expected, [string]$Name)
    if ($Actual -eq $Expected) { $Script:Pass++ } else { $Script:Fail++; Write-Host "FAIL: $Name　期望 [$Expected] 實得 [$Actual]" -ForegroundColor Red }
}
function Section { param([string]$Name) Write-Host "-- $Name" -ForegroundColor Cyan }

$isWin = ($PSVersionTable.PSEdition -eq 'Desktop') -or ($env:OS -eq 'Windows_NT')
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('cgtest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null
if (-not $isWin) {
    foreach ($v in @('LOCALAPPDATA', 'APPDATA', 'USERPROFILE', 'WINDIR')) {
        $d = Join-Path $tmp ('env-' + $v)
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        [Environment]::SetEnvironmentVariable($v, $d)
    }
    $env:COMPUTERNAME = 'TESTPC'
}

. (Join-Path $root 'guard.ps1') -Mode Lib

function Reset-Env {
    $Script:Cfg = Get-DefaultConfig
    $Script:Cfg.Rc.ProjectsRoot = Join-Path $tmp 'projects'
    $Script:State = Get-NewState
    $Script:ConfigProblems = @()
    $Script:DryRunEffective = $false
    $Script:ForceProbe = $false
    $Script:Incident = $false
    $Script:P = @{
        Home = $tmp; Logs = (Join-Path $tmp 'logs'); RcDir = (Join-Path $tmp 'rc'); StateDir = (Join-Path $tmp 'state')
        State = (Join-Path $tmp 'state\state.json'); Projects = (Join-Path $tmp 'state/projects.json'); Inbox = (Join-Path $tmp 'inbox')
        Done = (Join-Path $tmp 'done'); Helper = (Join-Path $tmp 'hiddenrun.exe'); Elevated = (Join-Path $tmp 'elevated'); Cache = (Join-Path $tmp 'cache'); SyncHost = ''
    }
    foreach ($d in @($Script:P.Logs, $Script:P.RcDir, (Join-Path $tmp 'state'), $Script:P.Inbox, $Script:P.Done)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    $Script:LogFile = Join-Path $tmp 'guard.log'
}
Reset-Env

# Windows 命令列解析（CommandLineToArgvW 規則），用來驗證引號處理
function Split-WinArgs {
    param([string]$Cmd)
    $res = New-Object System.Collections.Generic.List[string]
    $cur = New-Object System.Text.StringBuilder
    $inQ = $false; $any = $false; $i = 0
    while ($i -lt $Cmd.Length) {
        $c = $Cmd[$i]
        if ($c -eq '\') {
            $n = 0
            while ($i -lt $Cmd.Length -and $Cmd[$i] -eq '\') { $n++; $i++ }
            if ($i -lt $Cmd.Length -and $Cmd[$i] -eq '"') {
                [void]$cur.Append(('\' * [int][Math]::Floor($n / 2)))
                if ($n % 2 -eq 1) { [void]$cur.Append('"'); $i++ }
            }
            else { [void]$cur.Append(('\' * $n)) }
            $any = $true; continue
        }
        if ($c -eq '"') {
            if ($inQ -and $i + 1 -lt $Cmd.Length -and $Cmd[$i + 1] -eq '"') { [void]$cur.Append('"'); $i += 2; $any = $true; continue }
            $inQ = -not $inQ; $any = $true; $i++; continue
        }
        if (-not $inQ -and ($c -eq ' ' -or $c -eq "`t")) {
            if ($any) { $res.Add($cur.ToString()); [void]$cur.Clear(); $any = $false }
            $i++; continue
        }
        [void]$cur.Append($c); $any = $true; $i++
    }
    if ($any) { $res.Add($cur.ToString()) }
    return , $res.ToArray()
}

# ════════════════════════════════════════════════════════════ 純函式
Section '引號處理'
$cases = @(
    @('plain'), @('with space', 'C:\Program Files\x\'), @('', 'a"b', 'back\\slash\', '\\server\share\'),
    @('--name', 'DESKTOP-ABC main', '--debug-file', 'C:\Users\me\AppData\Local\ClaudeGuard\rc\main.debug.log'),
    @('中文 路徑', '[ClaudeGuard 連線測試 abc] 請把 abc 寫入 C:\x\y.pong'), @("tab`there", 'quote"', '"', '\"')
)
foreach ($c in $cases) {
    $joined = ConvertTo-ArgString $c
    $back = Split-WinArgs $joined
    $ok = ($back.Count -eq $c.Count)
    for ($i = 0; $ok -and $i -lt $c.Count; $i++) { $ok = ($back[$i] -ceq $c[$i]) }
    Assert-True $ok "引號往返：$joined"
}

Section '版本'
Assert-Eq (Compare-Ver '2.37337.1' '2.37337.1.0') 0 'MSIX 四段 vs 三段'
Assert-Eq (Compare-Ver '2.37338.0' '2.37337.1') 1 '較新'
Assert-Eq (Compare-Ver '1.3109.0' '2.0.0') -1 '較舊'
Assert-True ($null -eq (Compare-Ver '' '1.0')) '無法解析回傳 null'
Assert-Eq (Select-MaxVersion @('2.37337.1', '2.37338.0', '2.4.0')) '2.37338.0' '最大版本'
Assert-Eq (ConvertFrom-ReleaseUrl 'https://downloads.claude.ai/releases/win32/x64/2.37337.1/ClaudeSetup-ba51ab579cc4029765083ec9f9f0bd23d37a32ee.exe') '2.37337.1' '下載網址版本'
Assert-Eq (ConvertFrom-ReleaseUrl 'https://example.com/x.exe') '' '非下載網址'
Assert-Eq (Get-ExeVersion 'C:\Program Files\WindowsApps\Claude_2.37337.1.0_x64__pzs8sxrjxfjjc\app\claude.exe') '2.37337.1.0' 'MSIX 路徑版本'
Assert-Eq (Get-ExeVersion 'C:\Users\me\AppData\Local\AnthropicClaude\app-1.3109.0\claude.exe') '1.3109.0' 'Squirrel 路徑版本'

Section '會話網址與錯誤訊息'
Assert-Eq (Find-RcSessionId "2026 x View: https://claude.ai/code/session_01DiUkqY2kzbUbDmW1w96rfi?from=cli&m=0") 'session_01DiUkqY2kzbUbDmW1w96rfi' '解析會話 ID'
Assert-Eq (Find-RcSessionId "a https://claude.ai/code/session_AAAAAAAAAA1 b https://claude.ai/code/session_BBBBBBBBBB2") 'session_BBBBBBBBBB2' '取最後一個'
Assert-Eq (Find-RcSessionId 'https://claude.ai/code?environment=env_123') '' '伺服器網址不算'
Assert-Eq ((Get-RcFatal "2026-10-14 10:00:00 Error: Workspace not trusted. Run claude in this directory").code) 'trust' '信任錯誤'
Assert-Eq ((Get-RcFatal 'You must be logged in to use Remote Control.').code) 'login' '登入錯誤'
Assert-Eq ((Get-RcFatal "Remote Control isn't enabled for this account").code) 'account' '帳號錯誤'
Assert-True ($null -eq (Get-RcFatal "Connected. Session URL ready")) '正常訊息不算'

Section '指令名稱'
$cmdCases = @{
    'restart' = 'restart|'; 'Restart.txt' = 'restart|'; 'newproj-Demo' = 'newproj|demo'; 'rc-off-main' = 'rc-off|main'
    'restart-rc-main' = 'restart-rc|main'; 'restart-rc' = 'restart-rc|'; '重啟' = 'restart|'; 'stopproj-x.docx' = 'stopproj|x'
    'probe' = 'probe|'; 'deep-force' = 'deep-force|'; 'desktop-off' = 'desktop-off|'
}
foreach ($k in $cmdCases.Keys) {
    $p = ConvertFrom-CommandName $k
    $got = ''
    if ($p) { $got = "$($p.Cmd)|$($p.Arg)" }
    Assert-Eq $got $cmdCases[$k] "指令 $k"
}
Assert-True ($null -eq (ConvertFrom-CommandName 'newproj-bad name')) '名稱含空白被拒'
Assert-True ($null -eq (ConvertFrom-CommandName 'rm -rf')) '未知指令被拒'
$tk = ConvertFrom-CommandName 'pause@abc'
Assert-Eq "$($tk.Cmd)|$($tk.Token)" 'pause|abc' 'token'
Assert-True (Test-IgnoredInboxEntry 'desktop.ini') '忽略 desktop.ini'
Assert-True (Test-IgnoredInboxEntry '.849C9593') '忽略隱藏'
Assert-True (Test-IgnoredInboxEntry 'x.tmp') '忽略暫存'
Assert-True (-not (Test-IgnoredInboxEntry 'restart')) '保留指令'

Section '檔案增量讀取'
$f = Join-Path $tmp 'delta.log'
[IO.File]::WriteAllText($f, ((1..200 | ForEach-Object { "line $_ abcdefghij" }) -join "`n") + "`n")
$first = Read-FileDelta -Path $f -Key 't1' -FirstTailKB 1
Assert-True ($first.Length -le 1024 -and $first -match 'line 200') '首次只讀尾端'
[IO.File]::AppendAllText($f, "NEW1`n")
Assert-Eq (Read-FileDelta -Path $f -Key 't1') "NEW1`n" '讀到新增內容'
Assert-Eq (Read-FileDelta -Path $f -Key 't1') '' '沒有新增'
[IO.File]::WriteAllText($f, "rotated`n")
Assert-Eq (Read-FileDelta -Path $f -Key 't1') "rotated`n" '檔案變小視為輪替'

$f2 = Join-Path $tmp 'delta2.log'
[IO.File]::WriteAllText($f2, ((1..200 | ForEach-Object { "other $_ xxxxxxxxxxxxxxxxxxxx" }) -join "`n") + "`n")
$sw = Read-FileDelta -Path $f2 -Key 't1' -FirstTailKB 1
Assert-True ($sw.Length -le 1024 -and $sw -match 'other 200') '換檔案時當作第一次讀（只讀尾端）'

Section '連線與輸出工具'
Assert-True (Test-LoopbackAddr '127.0.0.1') '127.0.0.1 是本機'
Assert-True (Test-LoopbackAddr '::1') '::1 是本機'
Assert-True (Test-LoopbackAddr '[::1]') '[::1] 是本機'
Assert-True (Test-LoopbackAddr '::ffff:127.0.0.1') 'IPv4 對應的本機'
Assert-True (-not (Test-LoopbackAddr '160.79.104.10')) '外部 IPv4'
Assert-True (-not (Test-LoopbackAddr '2607:6bc0::10')) '外部 IPv6'
$sup = "old [err] Error: Workspace not trusted`n=== [start] 已啟動 pid=1 ===`nfine`n=== [exit] 已結束 code=0 ===`n=== [start] 已啟動 pid=2 ===`nConnected`n"
Assert-True ((Get-TextAfterLastStart $sup) -match '^=== \[start\] 已啟動 pid=2') '只取最後一次啟動之後'
Assert-True ($null -eq (Get-RcFatal (Get-TextAfterLastStart $sup))) '上一個子程序的錯誤不算'
Assert-Eq (Get-TextAfterLastStart 'no marker') 'no marker' '沒有標記時取全部'

Section '對話紀錄中的測試碼（端對端送達）'
$projRoot = Join-Path $env:USERPROFILE '.claude\projects'
$srvDir = 'C:\Users\me\ClaudeProjects'
$key = ConvertTo-ProjectKey $srvDir
Assert-Eq $key 'C--Users-me-ClaudeProjects' '專案目錄名稱規則'
New-Item -ItemType Directory -Path (Join-Path $projRoot $key) -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $projRoot ($key + '--claude-worktrees-w1')) -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $projRoot 'C--Users-me-ClaudeProjectsX') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $projRoot 'C--Users-me-AppData-Local-ClaudeGuard-probe') -Force | Out-Null
$dirs = @(Get-ProjectTranscriptDirs $srvDir)
Assert-Eq $dirs.Count 2 '本身與 worktree，不含名稱相近的其他資料夾'
$nowReal = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
[IO.File]::WriteAllText((Join-Path $projRoot 'C--Users-me-AppData-Local-ClaudeGuard-probe\s.jsonl'), '{"msg":"nonce111"}')
[IO.File]::WriteAllText((Join-Path $projRoot 'C--Users-me-ClaudeProjectsX\s.jsonl'), '{"msg":"nonce111"}')
Assert-True (-not (Test-NonceInTranscripts -ProjectDir $srvDir -Nonce 'nonce111' -SinceUnix $nowReal)) '其他資料夾的紀錄不算'
[IO.File]::WriteAllText((Join-Path $projRoot ($key + '--claude-worktrees-w1\a.jsonl')), '{"type":"user","text":"[ClaudeGuard 連線測試 nonce111]"}')
Assert-True (Test-NonceInTranscripts -ProjectDir $srvDir -Nonce 'nonce111' -SinceUnix $nowReal) 'worktree 會話的紀錄也算'
Assert-True (-not (Test-NonceInTranscripts -ProjectDir $srvDir -Nonce 'nonce222' -SinceUnix $nowReal)) '沒有測試碼'
$old = Join-Path $projRoot ($key + '\old.jsonl')
[IO.File]::WriteAllText($old, 'nonce333')
[IO.File]::SetLastWriteTimeUtc($old, [DateTime]::UtcNow.AddHours(-2))
Assert-True (-not (Test-NonceInTranscripts -ProjectDir $srvDir -Nonce 'nonce333' -SinceUnix $nowReal)) '送出前就存在的舊紀錄不算'
Assert-True ((Get-NewestJsonlAgeSec $srvDir) -lt 60) '閒置判斷含 worktree 紀錄'
Assert-Eq (Get-NewestJsonlAgeSec 'C:\nowhere\x') 999999 '沒有紀錄的資料夾視為閒置'
Remove-Item -LiteralPath (Join-Path $env:USERPROFILE '.claude') -Recurse -Force

Section 'Desktop log 訊號'
$sig = Get-DesktopLogSignals "[info] autoUpdater: update-downloaded 2.37338.0`n[info] Chrome/138.0.7204.97 Electron/37.2.1`n[info] beforeQuitForUpdate fired`n"
Assert-True $sig.Suspect '偵測更新嫌疑'
Assert-True ($sig.Versions -contains '2.37338.0') '抓到目標版號'
Assert-True (-not ($sig.Versions -contains '0.7204.97')) '不誤抓 Chrome 版號'
$Script:Cfg.Desktop.CleanQuitRegex = 'will-quit'
Assert-True (Get-DesktopLogSignals "app will-quit`n").CleanQuit '乾淨退出'
Reset-Env

Section '設定合併與狀態存檔'
$base = Get-DefaultConfig
Merge-Into -Base $base -Over @{ Desktop = @{ UpdateGraceMin = 5 }; Rc = @{ Servers = @(@{ Name = 'x' }) } }
Assert-Eq $base.Desktop.UpdateGraceMin 5 '覆寫巢狀值'
Assert-Eq $base.Desktop.HungSec 120 '保留未覆寫值'
Assert-Eq @($base.Rc.Servers).Count 1 '陣列整個取代'
$st = Get-NewState
$st.events = @(@{ at = 1; msg = '一則' })
$s1 = Get-SubDict $st.rc 'main'
$s1.restartTimes = @([int64]1791948509)
$s1.problem = $null
$s1.e2e = @{ ok = $null; why = 'x' }
$sp = Join-Path $tmp 'st.json'
Write-JsonFile -Path $sp -Obj $st
$back = Read-JsonFile $sp
Assert-Eq @($back.events).Count 1 '單元素陣列保持陣列'
Assert-Eq $back.events[0].msg '一則' '中文內容'
Assert-Eq @($back.rc.main.restartTimes)[0] 1791948509 '大整數'
Assert-True ($back.rc.main.e2e -is [hashtable]) '巢狀物件轉回 hashtable'
Assert-True ($null -eq $back.rc.main.e2e.ok) 'null 保留'

Section 'RC 伺服器清單與 spec'
$Script:Cfg.Rc.Servers = @(@{ Name = 'Main' }, @{ Name = 'bad name' }, @{ Name = 'main' })
Write-JsonFile -Path $Script:P.Projects -Obj @{ projects = @(@{ Name = 'demo' }) }
$srvs = @(Get-RcServers)
Assert-Eq $srvs.Count 2 'main 去重、壞名稱略過、加上動態專案'
Assert-Eq $srvs[0].Name 'main' '名稱轉小寫'
Assert-Eq $srvs[0].Dir $Script:Cfg.Rc.ProjectsRoot 'main 預設在專案根目錄'
Assert-Eq $srvs[1].Dir (Join-Path $Script:Cfg.Rc.ProjectsRoot 'demo') '動態專案在子資料夾'
Assert-True $srvs[1].Dynamic '動態旗標'
Assert-Eq @(Get-RcServers | Where-Object { $_.Name -eq 'demo' }).Count 1 '可直接接 Where-Object'
$spec = Get-RcSpecText -Srv $srvs[0] -Cli 'C:\x\claude.exe'
$specLines = $spec -split "`r`n"
Assert-True ($specLines -contains 'exe=C:\x\claude.exe') 'spec exe'
$argLines = @($specLines | Where-Object { $_ -like 'arg=*' })
Assert-Eq $argLines[0] 'arg=remote-control' '第一個參數'
Assert-True ($specLines -contains 'arg=bypassPermissions') '預設免核准模式'
Assert-True ($specLines -contains 'arg=--verbose') '額外參數'
Assert-True ($specLines -contains 'unset=ANTHROPIC_API_KEY') '清除 API key'
Assert-True ($specLines -contains 'restart=1') '自動重啟'
Assert-True ($specLines -contains 'console=0' -and $specLines -contains 'stdin=close') '預設啟動方式 pipe'
(Get-SubDict $Script:State.rc 'main').launchMode = 'console'
$specLines = (Get-RcSpecText -Srv $srvs[0] -Cli 'C:\x\claude.exe') -split "`r`n"
Assert-True ($specLines -contains 'console=1') '自動切換後的主控台模式'
$Script:Cfg.Rc.LaunchMode = 'pipe-keep'
$specLines = (Get-RcSpecText -Srv $srvs[0] -Cli 'C:\x\claude.exe') -split "`r`n"
Assert-True ($specLines -contains 'stdin=keep' -and $specLines -contains 'console=0') '設定固定的啟動方式優先'
$srvs[0].LaunchMode = 'console'
Assert-Eq (Get-RcLaunchMode $srvs[0]) 'console' '個別伺服器設定最優先'
Remove-Item -LiteralPath $Script:P.Projects -Force
Reset-Env

Section 'inbox 指令'
New-Item -ItemType File -Path (Join-Path $Script:P.Inbox 'restart.txt') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $Script:P.Inbox 'newproj-demo') -Force | Out-Null
New-Item -ItemType File -Path (Join-Path $Script:P.Inbox 'desktop.ini') -Force | Out-Null
New-Item -ItemType File -Path (Join-Path $Script:P.Inbox 'garbage') -Force | Out-Null
$cmds = @(Get-InboxCommands)
Assert-Eq $cmds.Count 2 '兩個有效指令'
Assert-True (@($cmds | Where-Object { $_.Cmd -eq 'newproj' -and $_.Arg -eq 'demo' }).Count -eq 1) '資料夾也可當指令'
Assert-Eq @(Get-ChildItem -LiteralPath $Script:P.Done).Count 3 '處理過的移到 done（含不認得的）'
Assert-True (Test-Path -LiteralPath (Join-Path $Script:P.Inbox 'desktop.ini')) '忽略的檔案留著'
$Script:Cfg.Remote.Token = 'abc'
New-Item -ItemType File -Path (Join-Path $Script:P.Inbox 'pause') -Force | Out-Null
New-Item -ItemType File -Path (Join-Path $Script:P.Inbox 'resume@abc') -Force | Out-Null
$cmds = @(Get-InboxCommands)
Assert-Eq $cmds.Count 1 'token 不符的被忽略'
Assert-Eq $cmds[0].Cmd 'resume' 'token 相符的保留'
Reset-Env

if (-not $isWin) {
    Section 'Invoke-Exe（.NET 以 Windows 規則解析參數）'
    $r = Invoke-Exe -File '/usr/bin/printf' -Arguments @('%s\n', 'a b', 'c"d', 'back\slash', '中文 字') -TimeoutSec 10
    Assert-Eq (($r.Out.TrimEnd("`n") -split "`n") -join '|') 'a b|c"d|back\slash|中文 字' '參數完整傳遞'
    $env:ANTHROPIC_API_KEY = 'leak'
    $r = Invoke-Exe -File '/bin/sh' -Arguments @('-c', 'echo "[$ANTHROPIC_API_KEY][$NO_COLOR]"') -TimeoutSec 10 -CleanEnv
    Assert-Eq $r.Out.Trim() '[][1]' '清除 API key、設定 NO_COLOR'
    Remove-Item Env:\ANTHROPIC_API_KEY
    $r = Invoke-Exe -File '/bin/sleep' -Arguments @('3') -TimeoutSec 1
    Assert-True $r.TimedOut '逾時'
}

# ════════════════════════════════════════════════════════════ 假函式（取代 Windows 專屬呼叫）
$Script:Actions = New-Object System.Collections.ArrayList
$Script:FakeNow = [int64]1800000000
$Script:FakeLog = ''
$Script:FakeDelta = @{ out = ''; debug = '' }
function Get-UnixNow { return [int64]$Script:FakeNow }
function Start-Sleep { param($Seconds, $Milliseconds) }
function Read-FileDelta {
    param([string]$Path, [string]$Key, [int]$FirstTailKB = 64, [int]$MaxReadKB = 1024)
    if ($Key -eq 'desktop.main') { $t = $Script:FakeLog; $Script:FakeLog = ''; return $t }
    if ($Key -like '*.out') { $t = $Script:FakeDelta.out; $Script:FakeDelta.out = ''; return $t }
    if ($Key -like '*.debug') { $t = $Script:FakeDelta.debug; $Script:FakeDelta.debug = ''; return $t }
    return ''
}
function Start-Desktop { param($Inst, $Why) [void]$Script:Actions.Add('start'); return $true }
function Stop-Desktop {
    param($Facts, [switch]$SkipIdle, [switch]$Hard, $Why)
    $n = 'stop'
    if ($Hard) { $n += '-hard' }
    if ($SkipIdle) { $n += '-noidle' }
    [void]$Script:Actions.Add($n)
}
function Invoke-DesktopUpdate { param($Why) [void]$Script:Actions.Add('update'); return @{ ok = $true; why = 'fake' } }
function Invoke-DeepRepair { param($Facts, $Why) [void]$Script:Actions.Add('deep'); return @{ ok = $true; why = 'fake' } }
function Get-DesktopFacts { param($Snap, [switch]$RefreshInstall) return $Script:FakeFacts }
function Get-LatestDesktop { param([switch]$Force) return @{ version = $Script:FakeLatest; url = 'x'; checkedAt = 0 } }
function Get-DesktopLogPath { param($Inst) return 'fake' }
function Get-ProcSnapshot { return $Script:FakeSnap }
function Find-DesktopProcs { param($Snap, $Inst) return @{ Main = $null; All = @() } }
function Get-DesktopInstall { param([switch]$Refresh) return $Script:FakeFacts.Inst }
function Wait-Idle { return $true }

function New-Facts {
    param([bool]$Running, [string]$Ver = '2.37337.1', $Responding = $true, [int]$Age = 600, [string]$Installed = '2.37337.1.0', [bool]$Updater = $false)
    $main = $null
    $rv = ''
    if ($Running) { $main = [pscustomobject]@{ Pid = 1234; Path = 'C:\fake\claude.exe' }; $rv = $Ver }
    return @{ Inst = @{ Type = 'MSIX'; Version = $Installed; Root = 'C:\fake'; Aumid = 'x!y' }; Main = $main; Pids = @(1234); Running = $Running
        Responding = $Responding; RunningVersion = $rv; AgeSec = $Age; Updater = $Updater }
}
function Reset-Desktop {
    Reset-Env
    $Script:Actions.Clear()
    $Script:FakeNow = [int64]1800000000
    $Script:FakeLatest = '2.37337.1'
    $Script:FakeLog = ''
    $Script:FakeSnap = @{}
}
function Get-ActionText { return ($Script:Actions -join ',') }

# ════════════════════════════════════════════════════════════ Desktop 狀態機
Section 'Desktop：正常'
Reset-Desktop
$Script:FakeFacts = New-Facts -Running $true
$r = Step-Desktop -Snap @{} -Reason 'Patrol'
Assert-True $r.Healthy '正常時健康'
Assert-Eq (Get-ActionText) '' '正常時不動作'

Section 'Desktop：更新 → 等待 → 逾時修復 → 驗證'
Reset-Desktop
$Script:FakeFacts = New-Facts -Running $true
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
$Script:FakeLog = "[info] update-downloaded 2.37338.0`n[info] beforeQuitForUpdate`n"
$Script:FakeFacts = New-Facts -Running $false
$r = Step-Desktop -Snap @{} -Reason 'Patrol'
Assert-True (-not $r.Healthy) '更新中不算健康'
Assert-Eq $Script:State.desktop.phase 'updatewait' '進入等待更新'
Assert-Eq $Script:State.desktop.updateTarget '2.37338.0' '記下目標版號'
Assert-Eq (Get-ActionText) '' '等待期間不搶著啟動'
$Script:FakeNow += 5 * 60
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
Assert-Eq (Get-ActionText) '' '5 分鐘後仍在等'
$Script:FakeNow += 16 * 60
$r = Step-Desktop -Snap @{} -Reason 'Patrol'
Assert-Eq (Get-ActionText) 'stop-hard-noidle,start' '逾時 → R3（清殘留、停服務、啟動）'
Assert-Eq $Script:State.desktop.phase 'verify' '進入驗證'
Assert-Eq $Script:State.desktop.expectVersion '2.37338.0' '驗證目標版號'
$Script:Actions.Clear()
$Script:FakeNow += 120
$Script:FakeLatest = '2.37338.0'
$Script:FakeFacts = New-Facts -Running $true -Ver '2.37338.0' -Installed '2.37338.0.0' -Age 100
$r = Step-Desktop -Snap @{} -Reason 'Patrol'
Assert-Eq $Script:State.desktop.phase 'normal' '驗證成功回到正常'
Assert-True $r.Healthy '驗證成功即健康'
Assert-True (@($Script:State.events | Where-Object { $_.msg -like '*修復成功*' }).Count -ge 1) '記錄修復成功'

Section 'Desktop：更新後不是最新 → 立即 R4'
Reset-Desktop
$Script:State.desktop.knownRunning = '2.37337.1'
$Script:FakeLatest = '2.37339.0'
$Script:FakeFacts = New-Facts -Running $true -Ver '2.37338.0' -Installed '2.37338.0.0'
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
Assert-Eq (Get-ActionText) 'stop-hard-noidle,update,start' '不等 20 分鐘直接更新（裝完沒起來就啟動）'
Assert-Eq $Script:State.desktop.expectVersion '2.37339.0' '期望最新版'

Section 'Desktop：沒在執行 → R1；驗證失敗 → R2'
Reset-Desktop
$Script:FakeFacts = New-Facts -Running $false
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
Assert-Eq (Get-ActionText) 'start' 'R1 啟動'
$Script:Actions.Clear()
$Script:FakeNow += 100
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
Assert-Eq (Get-ActionText) 'stop,start' 'R1 失敗升級 R2'
Assert-Eq $Script:State.desktop.step 2 '記錄步驟 2'

Section 'Desktop：冷卻中排隊，程式自行恢復則取消'
$Script:Actions.Clear()
$Script:FakeNow += 100
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
Assert-Eq (Get-ActionText) '' 'R3 在冷卻中先排隊'
Assert-Eq $Script:State.desktop.pendingStep 3 '待辦步驟 3'
$Script:FakeNow += 30
$Script:FakeFacts = New-Facts -Running $true -Age 120
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
Assert-Eq $Script:State.desktop.pendingStep 0 '自行恢復後取消'
Assert-Eq (Get-ActionText) '' '不做多餘的重啟'

Section 'Desktop：無回應'
Reset-Desktop
$Script:FakeFacts = New-Facts -Running $true -Responding $false
$r = Step-Desktop -Snap @{} -Reason 'Patrol'
Assert-True (-not $r.Healthy) '第一次看到無回應先觀察'
Assert-Eq (Get-ActionText) '' '還不動作'
$Script:FakeNow += 150
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
Assert-Eq (Get-ActionText) 'stop-noidle,start' '超過 HungSec → R2（不等閒置）'

Section 'Desktop：已安裝新版但執行舊版'
Reset-Desktop
$Script:FakeLatest = '2.37338.0'
$Script:FakeFacts = New-Facts -Running $true -Ver '2.37337.1' -Installed '2.37338.0.0'
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
Assert-Eq (Get-ActionText) 'stop,start' '重啟以套用'
Assert-Eq $Script:State.desktop.expectVersion '2.37338.0.0' '期望已安裝版本'

Section 'Desktop：手動關閉推斷'
Reset-Desktop
$Script:Cfg.Desktop.InferManualQuit = $true
$Script:Cfg.Desktop.CleanQuitRegex = 'will-quit'
$Script:FakeLog = "[info] app will-quit`n"
$Script:FakeFacts = New-Facts -Running $false
$r = Step-Desktop -Snap @{} -Reason 'Patrol'
Assert-True $r.Healthy '手動關閉視為正常'
Assert-True $Script:State.desktop.softOff '記錄手動關閉'
Assert-Eq (Get-ActionText) '' '不拉起'
[void](Step-Desktop -Snap @{} -Reason 'Event')
Assert-Eq (Get-ActionText) 'start' '登入/開機事件仍會啟動'

Section 'Desktop：假訊號'
Reset-Desktop
$Script:FakeFacts = New-Facts -Running $true
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
$Script:FakeLog = "[info] checking update-downloaded`n"
$r = Step-Desktop -Snap @{} -Reason 'Patrol'
Assert-True $r.Healthy '程式仍在、版本未變 → 假訊號'
Assert-Eq (Get-ActionText) '' '假訊號不動作'
Assert-True ((Get-Content -LiteralPath $Script:LogFile -Raw) -match '假訊號') '記錄假訊號'

Section 'Desktop：長期落後最新版'
Reset-Desktop
$Script:FakeLatest = '2.37339.0'
$Script:FakeFacts = New-Facts -Running $true -Ver '2.37337.1'
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
Assert-Eq (Get-ActionText) '' '剛發現落後先等內建更新'
$Script:FakeNow += 13 * 3600
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
Assert-Eq (Get-ActionText) 'stop-hard-noidle,update,start' '超過 12 小時 → R4'

Section 'Desktop：使用者關閉'
Reset-Desktop
$Script:State.desktop.userOff = $true
$Script:FakeFacts = New-Facts -Running $false
$r = Step-Desktop -Snap @{} -Reason 'Event'
Assert-True $r.Healthy 'desktop-off 後不拉起'
Assert-Eq (Get-ActionText) '' '無動作'

Section 'Desktop：偵測不到安裝時不升級修復'
Reset-Desktop
$Script:FakeFacts = New-Facts -Running $false
$Script:FakeFacts.Inst.Type = 'None'
$r = Step-Desktop -Snap @{} -Reason 'Patrol'
Assert-True $r.Healthy '視為正常（只回報）'
Assert-Eq (Get-ActionText) '' '不動作'
Assert-True ($Script:State.desktop.summary -match '找不到') '狀態說明原因'

# ════════════════════════════════════════════════════════════ 端對端測試（真實流程，替換 CLI 與時間）
Section 'RC 端對端：送達判定'
Reset-Desktop
function Start-Sleep { param($Seconds, $Milliseconds) if ($Seconds) { $Script:FakeNow += [int64]$Seconds } }
$Script:FakeSend = @{ Code = 0; Out = '{"ok":true,"session_id":"session_01X","url":"u"}'; Err = ''; TimedOut = $false }
$Script:FakeDelivered = $true
$Script:SentArgs = $null
function Invoke-Exe { param($File, $Arguments, $TimeoutSec, $WorkDir, [switch]$CleanEnv, $Env) $Script:SentArgs = @($Arguments); $Script:SentWorkDir = $WorkDir; return $Script:FakeSend }
function Test-NonceInTranscripts { param($ProjectDir, $Nonce, $SinceUnix) return $Script:FakeDelivered }
$e2eSrv = @{ Name = 'main'; Dir = 'C:\Users\me\ClaudeProjects' }
(Get-SubDict $Script:State.rc 'main').sessionId = 'session_01ABCDEFGH'
$e = Invoke-RcE2E -Srv $e2eSrv -Cli 'C:\fake\claude.exe'
Assert-True ($e.ok -eq $true) '訊息出現在本機對話紀錄即通過'
Assert-True ($e.why -match '已送達') '說明為已送達'
Assert-True ($Script:SentArgs -contains '--cloud' -and $Script:SentArgs -contains 'session_01ABCDEFGH') '以 --cloud 送到該會話'
Assert-True ($Script:SentWorkDir -like '*probe') '送訊息的 CLI 在獨立資料夾執行'
$Script:FakeDelivered = $false
$e = Invoke-RcE2E -Srv $e2eSrv -Cli 'C:\fake\claude.exe'
Assert-True ($e.ok -eq $false) '沒有送達就失敗'
$Script:FakeSend = @{ Code = 1; Out = '{"ok":false,"session_id":"session_01ABCDEFGH","error":"Session not found: session_01ABCDEFGH"}'; Err = ''; TimedOut = $false }
$e = Invoke-RcE2E -Srv $e2eSrv -Cli 'C:\fake\claude.exe'
Assert-True ($null -eq $e.ok) '會話不存在不算失敗'
Assert-Eq ([string](Get-SubDict $Script:State.rc 'main').sessionId) '' '清掉失效的會話 ID'
(Get-SubDict $Script:State.rc 'main').sessionId = 'session_01ABCDEFGH'
$Script:FakeSend = @{ Code = 1; Out = ''; Err = 'Error: Attaching to an existing cloud session is not enabled for your account.'; TimedOut = $false }
$e = Invoke-RcE2E -Srv $e2eSrv -Cli 'C:\fake\claude.exe'
Assert-True ($null -eq $e.ok) '不支援時不算失敗'
Assert-True ([int64](Get-SubDict $Script:State.rc 'main').e2eUnsupportedUntil -gt $Script:FakeNow) '暫停端對端測試一段時間'
function Start-Sleep { param($Seconds, $Milliseconds) }
Remove-Item function:\Invoke-Exe, function:\Test-NonceInTranscripts

# ════════════════════════════════════════════════════════════ RC 狀態機
function Get-Cli { param([switch]$Refresh) return 'C:\fake\claude.exe' }
function Test-Internet { return $true }
function Write-RcSpec { param($Srv, $Cli) return $false }
function Read-RunFile { param($Path) return $Script:FakeRun }
function Test-SupervisorAlive { param($Run) return $Script:FakeSupAlive }
function Test-PidAlive { param([int]$ProcId) return ($Script:FakeAlivePids -contains $ProcId) }
function Get-ScheduledTask { param($TaskName, $ErrorAction) return [pscustomobject]@{ TaskName = $TaskName; State = 'Ready' } }
function Register-RcTask { param($Srv) [void]$Script:Actions.Add('register') }
function Start-RcTask { param($Srv) [void]$Script:Actions.Add('starttask') }
function Get-NetConnPids { return $Script:FakeConns }
function Get-DiskCliVersion { param([switch]$Force) return $Script:FakeCliVer }
function Get-AuthStatus { param($Cli) return @{ ok = $true; method = 'claude.ai'; text = '' } }
function Invoke-RcE2E {
    param($Srv, $Cli)
    [void]$Script:Actions.Add('e2e')
    $s = Get-SubDict $Script:State.rc $Srv.Name
    $s.e2eAt = Get-UnixNow
    $s.e2e = @{ at = (Get-UnixNow); ok = $Script:FakeE2E.ok; why = $Script:FakeE2E.why }
    return $Script:FakeE2E
}
function Restart-RcServer { param($Srv, $Why, [switch]$IgnoreLimit) [void]$Script:Actions.Add("restart:$Why"); return $true }
function Limit-DebugLog { param($Path) }
function Get-NewestJsonlAgeSec { param($ProjectDir) return $Script:FakeJsonlAge }

function Reset-Rc {
    Reset-Desktop
    $Script:Cfg.Rc.Servers = @(@{ Name = 'main' })
    New-Item -ItemType File -Path $Script:P.Helper -Force | Out-Null
    $Script:FakeRun = @{ state = 'running'; pid = 500; started = ($Script:FakeNow - 60); restarts = 0; lastexit = ''; lastexitat = 0; next = 0; supervisor = 400; updated = 0 }
    $Script:FakeSupAlive = $true
    $Script:FakeAlivePids = @(500)
    $created = (Get-Date).AddMinutes(-1)
    $Script:FakeSnap = @{
        500 = [pscustomobject]@{ Pid = 500; Ppid = 400; Name = 'claude.exe'; Path = ''; Cmd = 'claude remote-control'; Created = $created }
        501 = [pscustomobject]@{ Pid = 501; Ppid = 500; Name = 'claude.exe'; Path = ''; Cmd = 'session'; Created = $created.AddSeconds(5) }
    }
    $Script:FakeConns = @{ 501 = $true }
    $Script:FakeCliVer = '2.1.290'
    $Script:FakeE2E = @{ ok = $true; why = 'ok' }
    $Script:FakeJsonlAge = 99999
    $Script:FakeDelta = @{ out = ''; debug = '' }
    $dbg = Join-Path $Script:P.RcDir 'main.debug.log'
    Set-Content -LiteralPath $dbg -Value 'x'
    (Get-Item -LiteralPath $dbg).LastWriteTimeUtc = [DateTime]::UtcNow
}
function Get-RcState { return $Script:State.rc['main'] }

Section 'RC：監督程式沒在跑'
Reset-Rc
$Script:FakeSupAlive = $false
$r = Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol'
Assert-True (-not $r.Healthy) '不健康'
Assert-Eq (Get-ActionText) 'starttask' '啟動排程工作'
Assert-Eq (Get-RcState).status 'STARTING' '狀態 STARTING'

Section 'RC：需要人處理的錯誤不空轉'
Reset-Rc
$Script:FakeRun.state = 'backoff'
$Script:FakeRun.pid = 0
$Script:FakeDelta.out = "2026-10-14 10:00:00 [err] Error: Workspace not trusted.`n"
$r = Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol'
Assert-True $r.Healthy '不讓修復迴圈空轉'
Assert-Eq (Get-RcState).status 'NEEDS-USER' '狀態 NEEDS-USER'
Assert-Eq (Get-RcState).problem.code 'trust' '原因：信任'

Section 'RC：新啟動 → 端對端測試通過'
Reset-Rc
$Script:FakeDelta.out = "Session URL: https://claude.ai/code/session_01ABCDEFGHIJKLMN`n"
$r = Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol'
Assert-Eq (Get-RcState).sessionId 'session_01ABCDEFGHIJKLMN' '取得會話 ID'
Assert-True ((Get-ActionText) -match 'e2e') '啟動後做端對端測試'
Assert-Eq (Get-RcState).status 'UP' '狀態 UP'
Assert-True (-not (Get-RcState).verifyPending) '驗證完成'
Assert-True $r.Healthy '健康'

Section 'RC：沒有連線要連續觀察才重啟'
Reset-Rc
$Script:FakeConns = @{}
$Script:FakeRun.started = $Script:FakeNow - 600
$r = Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol'
Assert-True (-not $r.Healthy) '先標記觀察'
Assert-True ($r.WaitSec -le 30) '30 秒內再看'
Assert-True ((Get-ActionText) -notmatch 'restart') '第一次不重啟'
$Script:FakeNow += 40
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ((Get-ActionText) -notmatch 'restart') '40 秒仍不重啟'
$Script:FakeNow += 60
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ((Get-ActionText) -match 'restart:沒有任何對外連線') '持續 90 秒以上才重啟'

Section 'RC：單次快照沒連線、隔很久才再看到，不累計'
Reset-Rc
$Script:FakeConns = @{}
$Script:FakeRun.started = $Script:FakeNow - 600
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
$Script:FakeNow += 1200
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ((Get-ActionText) -notmatch 'restart') '20 分鐘前的觀察不算連續'

Section 'RC：日誌顯示放棄重連'
Reset-Rc
$Script:FakeDelta.debug = "[bridge:repl] Reconnect exhausted (code=1002), falling back to poll loop`n"
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ((Get-ActionText) -notmatch 'restart') '剛換新子程序的那一輪：舊子程序留下的訊息不算'
$Script:FakeDelta.debug = "[bridge:repl] Reconnect exhausted (code=1002), falling back to poll loop`n"
$Script:FakeNow += 60
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ((Get-ActionText) -match 'restart:日誌顯示重連已放棄') '之後出現就立即重啟'

Section 'RC：debug log 本次啟動後沒寫過，不用來判斷'
Reset-Rc
$Script:FakeRun.started = $Script:FakeNow - 3600
(Get-Item -LiteralPath (Join-Path $Script:P.RcDir 'main.debug.log')).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-5)
$s = Get-SubDict $Script:State.rc 'main'
$s.pid = 500; $s.startedAt = $Script:FakeRun.started; $s.verifyPending = $false; $s.e2eAt = $Script:FakeNow; $s.cliVersion = '2.1.290'
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ((Get-ActionText) -notmatch 'restart') '不因沒有 debug log 而重啟'
Assert-Eq (Get-RcState).status 'UP' '有連線就是 UP'
Assert-True (Get-RcState).debugSilent '狀態註明 debug log 未寫入'

Section 'RC：上一個子程序的錯誤不算到新的頭上'
Reset-Rc
$Script:FakeDelta.out = "[err] Error: Workspace not trusted.`n=== [exit] 已結束 code=1 ===`n=== [start] 已啟動 pid=500 ===`nready`n"
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ($null -eq (Get-RcState).problem) '不標記 NEEDS-USER'
Assert-Eq (Get-RcState).status 'UP' '狀態 UP'

Section 'RC：連續快速結束 → 自動換啟動方式'
Reset-Rc
Remove-Item -LiteralPath (Join-Path $Script:P.RcDir 'main.kick') -Force -ErrorAction SilentlyContinue
$Script:FakeRun = @{ state = 'backoff'; pid = 0; started = ($Script:FakeNow - 8); restarts = 1; lastexit = '1'; lastexitat = ($Script:FakeNow - 3); next = ($Script:FakeNow + 5); supervisor = 400; updated = 0 }
for ($k = 1; $k -le 3; $k++) {
    [void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
    $Script:FakeNow += 30
    $Script:FakeRun.started = $Script:FakeNow - 8
    $Script:FakeRun.lastexitat = $Script:FakeNow - 3
}
Assert-Eq (Get-RcLaunchMode @{ Name = 'main' }) 'pipe-keep' '三次快速結束後改成 pipe-keep'
Assert-True (Test-Path -LiteralPath (Join-Path $Script:P.RcDir 'main.kick')) '跳過退避立即重試'
Assert-True (@($Script:State.events | Where-Object { $_.msg -like '*pipe → pipe-keep*' }).Count -eq 1) '記錄事件'
for ($k = 1; $k -le 3; $k++) {
    [void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
    $Script:FakeNow += 30
    $Script:FakeRun.started = $Script:FakeNow - 8
    $Script:FakeRun.lastexitat = $Script:FakeNow - 3
}
Assert-Eq (Get-RcLaunchMode @{ Name = 'main' }) 'console' '再三次改成主控台模式'

Section 'RC：已知原因的快速結束不換啟動方式'
Reset-Rc
$Script:FakeRun = @{ state = 'backoff'; pid = 0; started = ($Script:FakeNow - 8); restarts = 1; lastexit = '1'; lastexitat = ($Script:FakeNow - 3); next = ($Script:FakeNow + 5); supervisor = 400; updated = 0 }
for ($k = 1; $k -le 4; $k++) {
    $Script:FakeDelta.out = "=== [start] 已啟動 pid=9 ===`n[err] You must be logged in to use Remote Control.`n=== [exit] 已結束 code=1 ===`n"
    [void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
    $Script:FakeNow += 30
    $Script:FakeRun.started = $Script:FakeNow - 8
    $Script:FakeRun.lastexitat = $Script:FakeNow - 3
}
Assert-Eq (Get-RcLaunchMode @{ Name = 'main' }) 'pipe' '維持原方式'
Assert-Eq (Get-RcState).status 'NEEDS-USER' '標記 NEEDS-USER'

Section 'RC：設定固定啟動方式時不自動切換'
Reset-Rc
$Script:Cfg.Rc.LaunchMode = 'pipe'
$Script:FakeRun = @{ state = 'backoff'; pid = 0; started = ($Script:FakeNow - 8); restarts = 1; lastexit = '1'; lastexitat = ($Script:FakeNow - 3); next = ($Script:FakeNow + 5); supervisor = 400; updated = 0 }
for ($k = 1; $k -le 4; $k++) {
    [void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
    $Script:FakeNow += 30
    $Script:FakeRun.started = $Script:FakeNow - 8
    $Script:FakeRun.lastexitat = $Script:FakeNow - 3
}
Assert-Eq (Get-RcLaunchMode @{ Name = 'main' }) 'pipe' '固定 pipe'

Section 'RC：端對端連續失敗兩次才重啟'
Reset-Rc
$Script:FakeE2E = @{ ok = $false; why = '沒有回應' }
$r = Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol'
Assert-True (-not $r.Healthy) '第一次失敗先重試'
Assert-True ((Get-ActionText) -notmatch 'restart') '第一次不重啟'
$Script:FakeNow += 60
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ((Get-ActionText) -match 'restart:端對端測試連續失敗') '第二次失敗重啟'

Section 'RC：端對端不支援時改用 P1–P3'
Reset-Rc
$Script:FakeE2E = @{ ok = $null; why = '不支援：x' }
$r = Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol'
Assert-True $r.Healthy '健康'
Assert-Eq (Get-RcState).status 'UP' '狀態 UP'

Section 'RC：還沒拿到會話 ID 先等'
Reset-Rc
$Script:FakeE2E = @{ ok = $null; why = '還沒取得會話 ID' }
$r = Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol'
Assert-True (-not $r.Healthy) '啟動初期等網址'
Assert-True (Get-RcState).verifyPending '仍待驗證'

Section 'RC：日誌長時間沒動靜（閒置時重啟）'
Reset-Rc
$Script:FakeRun.started = $Script:FakeNow - 3600
(Get-Item -LiteralPath (Join-Path $Script:P.RcDir 'main.debug.log')).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-40)
$s = Get-SubDict $Script:State.rc 'main'
$s.pid = 500; $s.startedAt = $Script:FakeRun.started; $s.verifyPending = $false; $s.e2eAt = $Script:FakeNow; $s.cliVersion = '2.1.290'
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ((Get-ActionText) -match 'restart:日誌 \d+ 分鐘沒有活動') '軟性重啟'

Section 'RC：CLI 已更新（忙碌時等，閒置才重啟）'
Reset-Rc
$Script:FakeRun.started = $Script:FakeNow - 3600
$s = Get-SubDict $Script:State.rc 'main'
$s.pid = 500; $s.startedAt = $Script:FakeRun.started; $s.verifyPending = $false; $s.e2eAt = $Script:FakeNow; $s.cliVersion = '2.1.290'
$Script:FakeCliVer = '2.1.291'
$Script:FakeJsonlAge = 10
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ((Get-ActionText) -notmatch 'restart') '忙碌時不重啟'
Assert-Eq (Get-RcState).status 'DEGRADED' '標記 DEGRADED'
$Script:FakeJsonlAge = 99999
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
Assert-True ((Get-ActionText) -match 'restart:CLI 已更新到 2.1.291') '閒置後重啟'

Section 'RC：已停用'
Reset-Rc
(Get-SubDict $Script:State.rc 'main').off = $true
$r = Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol'
Assert-True $r.Healthy '停用時健康'
Assert-Eq (Get-ActionText) '' '無動作'

Section '狀態檔'
Reset-Rc
[void](Step-Rc -Snap $Script:FakeSnap -Reason 'Patrol')
$Script:FakeFacts = New-Facts -Running $true
[void](Step-Desktop -Snap @{} -Reason 'Patrol')
$txt = Get-StatusText
Assert-True ($txt -match '\[Desktop\]') '含 Desktop 區塊'
Assert-True ($txt -match '\[RC main\] UP') '含 RC 狀態'
Assert-True ($txt -match '整體：OK') '整體 OK'

Section '指令：pause / resume / newproj / stopproj'
function Start-RcServer { param($Name) [void]$Script:Actions.Add("startsrv:$Name"); return 'ok' }
function Stop-RcServer { param($Name, [switch]$KeepOff) [void]$Script:Actions.Add("stopsrv:$Name"); return 'ok' }
function Unregister-ScheduledTask { param($TaskName, $Confirm, $ErrorAction) [void]$Script:Actions.Add("unreg:$TaskName") }
Reset-Rc
Invoke-GuardCommand @{ Cmd = 'pause'; Arg = '' }
Assert-True $Script:State.guard.paused 'pause'
Invoke-GuardCommand @{ Cmd = 'resume'; Arg = '' }
Assert-True (-not $Script:State.guard.paused) 'resume'
Invoke-GuardCommand @{ Cmd = 'newproj'; Arg = 'demo' }
Assert-True (Test-Path -LiteralPath (Join-Path $Script:Cfg.Rc.ProjectsRoot 'demo')) '建立專案資料夾'
Assert-True ((Get-ActionText) -match 'startsrv:demo') '啟動專案伺服器'
Assert-Eq @(Get-RcServers | Where-Object { $_.Name -eq 'demo' }).Count 1 '專案出現在清單'
Invoke-GuardCommand @{ Cmd = 'stopproj'; Arg = 'demo' }
Assert-Eq @(Get-RcServers | Where-Object { $_.Name -eq 'demo' }).Count 0 '專案已移除'
Assert-True ((Get-ActionText) -match 'unreg:ClaudeGuard-RC-demo') '移除排程工作'
$Script:Cfg.Rc.MaxProjects = 1
Invoke-GuardCommand @{ Cmd = 'newproj'; Arg = 'a1' }
Invoke-GuardCommand @{ Cmd = 'newproj'; Arg = 'a2' }
Assert-True ($Script:State.lastCommand.result -match '上限') '專案數上限'

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($Script:Fail -eq 0) { Write-Host "全部通過：$($Script:Pass) 項" -ForegroundColor Green; exit 0 }
Write-Host "失敗 $($Script:Fail) 項，通過 $($Script:Pass) 項" -ForegroundColor Red
exit 1
