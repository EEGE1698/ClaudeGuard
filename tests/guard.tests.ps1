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
    foreach ($v in @('LOCALAPPDATA', 'APPDATA', 'USERPROFILE', 'WINDIR', 'ProgramFiles')) {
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
        Config = (Join-Path $tmp 'guard.json')
    }
    foreach ($d in @($Script:P.Logs, $Script:P.RcDir, (Join-Path $tmp 'state'), $Script:P.Inbox, $Script:P.Done, $Script:P.Cache)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    Remove-Item -LiteralPath $Script:P.Config -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $Script:P.Projects -Force -ErrorAction SilentlyContinue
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
Assert-True ($specLines -contains 'arg=--permission-mode' -and $specLines -contains 'arg=default') '內建預設權限模式：default（每個動作在手機核准）'
$Script:Cfg.Rc.DefaultPermissionMode = 'bypassPermissions'
Assert-True (((Get-RcSpecText -Srv $srvs[0] -Cli 'C:\x\claude.exe') -split "`r`n") -contains 'arg=bypassPermissions') '設為免核准時如實傳給 CLI'
$Script:Cfg.Rc.DefaultPermissionMode = 'default'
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

# ════════════════════════════════════════════════════════════ v0.3：Claude 檔案安全（不使用假函式）
$kb = 'skipDangerousModePermissionPrompt'

Section 'JSON 最小修改：插入一行'
$crlf = "{`r`n  `"model`": `"opus`",`r`n  `"env`": { `"A`": `"1`" }`r`n}`r`n"
$r = Set-JsonTopLevelBool -Json $crlf -Key $kb -Value $true
Assert-True ($r.ok -and $r.changed) 'CRLF：插入成功'
Assert-Eq $r.text "{`r`n  `"$kb`": true,`r`n  `"model`": `"opus`",`r`n  `"env`": { `"A`": `"1`" }`r`n}`r`n" 'CRLF：只多一行、換行符不變'
Assert-Eq ($r.text.Replace("  `"$kb`": true,`r`n", '')) $crlf 'CRLF：拿掉插入的一行 = 原文'
Assert-Eq (Get-JsonTopLevelBool -Json $r.text -Key $kb) 'true' '插入後讀得到 true'
$r = Set-JsonTopLevelBool -Json '{"model":"opus"}' -Key $kb -Value $true
Assert-Eq $r.text "{`"$kb`":true,`"model`":`"opus`"}" '單行無空白：格式一致'
$r = Set-JsonTopLevelBool -Json '{ "a": 1 }' -Key $kb -Value $true
Assert-Eq $r.text "{ `"$kb`": true, `"a`": 1 }" '單行有空白：格式一致'
$r = Set-JsonTopLevelBool -Json '{}' -Key $kb -Value $true
Assert-True ($r.ok -and (Get-JsonTopLevelBool -Json $r.text -Key $kb) -eq 'true') '空物件'
$r = Set-JsonTopLevelBool -Json "{ `n }" -Key $kb -Value $true
Assert-True ($r.ok -and (Get-JsonTopLevelBool -Json $r.text -Key $kb) -eq 'true') '只有空白的物件'
$nested = '{"permissions": {"skipDangerousModePermissionPrompt": false}, "a": 1}'
$r = Set-JsonTopLevelBool -Json $nested -Key $kb -Value $true
Assert-True ($r.ok -and $r.changed) '巢狀同名鍵不算頂層：另外插入'
$o = ConvertFrom-Json -InputObject $r.text
Assert-True ($o.permissions.skipDangerousModePermissionPrompt -eq $false -and $o.skipDangerousModePermissionPrompt -eq $true) '巢狀那個維持原值'
$tricky = '{"a": "x}\"{[", "b": [1, 2, {"c": "}"}], "u": "中文\u4e2d", "d": null, "e": 1.5e3}'
$r = Set-JsonTopLevelBool -Json $tricky -Key $kb -Value $true
Assert-True ($r.ok -and $r.changed) '字串內的括號與跳脫引號'
$o = ConvertFrom-Json -InputObject $r.text
Assert-True ($o.a -eq 'x}"{[' -and @($o.b).Count -eq 3 -and $o.e -eq 1500) '其他內容完全不變'
Assert-Eq ($r.text.Replace("`"$kb`":true,", '')) $tricky '拿掉插入的片段 = 原文'

Section 'JSON 最小修改：改值與拒絕'
$r = Set-JsonTopLevelBool -Json "{`n  `"$kb`": false,`n  `"a`": 1`n}" -Key $kb -Value $true
Assert-Eq $r.text "{`n  `"$kb`": true,`n  `"a`": 1`n}" 'false → true 只換一個字'
$r = Set-JsonTopLevelBool -Json "{`"$kb`": true}" -Key $kb -Value $true
Assert-True ($r.ok -and -not $r.changed) '已經是 true：不動'
$r = Set-JsonTopLevelBool -Json "{`"$kb`": `"yes`"}" -Key $kb -Value $true
Assert-True (-not $r.ok -and $r.reason -match '不是 true/false') '不是布林：拒絕'
foreach ($bad in @('{"a":1,}', '{ // c' + "`n" + ' "a": 1 }', '[1,2]', '', '{"a":', 'not json', '{"a" 1}', '{"a":1 "b":2}')) {
    $r = Set-JsonTopLevelBool -Json $bad -Key $kb -Value $true
    Assert-True (-not $r.ok -and -not $r.changed -and $r.text -ceq $bad) "不合法的 JSON 不動：$bad"
}
Assert-Eq (Get-JsonTopLevelBool -Json '{"a":1}' -Key $kb) 'absent' 'absent'
Assert-Eq (Get-JsonTopLevelBool -Json '{"skipDangerousModePermissionPrompt":"x"}' -Key $kb) 'other' 'other'
Assert-Eq (Get-JsonTopLevelBool -Json '{"a":' -Key $kb) 'invalid' 'invalid'

Section 'Set-ClaudeSettingBool：真實檔案'
$cdir = Join-Path $tmp 'claude-home'
New-Item -ItemType Directory -Path $cdir -Force | Out-Null
$sp = Join-Path $cdir 'settings.json'
$orig = "{`r`n  `"model`": `"opus`"`r`n}`r`n"
[IO.File]::WriteAllText($sp, $orig, (New-Object System.Text.UTF8Encoding($false)))
$before = (Get-Item -LiteralPath $sp).LastWriteTimeUtc
$r = Set-ClaudeSettingBool -Key $kb -Value $true -Path $sp
Assert-True ($r.ok -and $r.changed) '寫入成功'
Assert-True (Test-Path -LiteralPath $r.backup) '有備份'
Assert-Eq ([IO.File]::ReadAllText($r.backup)) $orig '備份 = 原文'
Assert-True (-not ($r.backup.StartsWith($cdir))) '備份不放在 ~/.claude'
Assert-Eq @(Get-ChildItem -LiteralPath $cdir -Force).Count 1 '~/.claude 沒有多餘檔案（無暫存檔、無備份）'
Assert-Eq ([IO.File]::ReadAllText($sp)) "{`r`n  `"$kb`": true,`r`n  `"model`": `"opus`"`r`n}`r`n" '只多了一行'
$bytes = [IO.File]::ReadAllBytes($sp)
Assert-True ($bytes[0] -eq 0x7B) '原本沒有 BOM：不加 BOM'
$nBak = @(Get-ChildItem -LiteralPath (Get-ConfigBackupDir)).Count
$r = Set-ClaudeSettingBool -Key $kb -Value $true -Path $sp
Assert-True ($r.ok -and -not $r.changed -and -not $r.backup) '已設定：不再備份、不改檔'
Assert-Eq @(Get-ChildItem -LiteralPath (Get-ConfigBackupDir)).Count $nBak '備份數量不變'
Assert-Eq (Get-ClaudeSettingBool -Key $kb -Path $sp) 'true' 'Get-ClaudeSettingBool'
# BOM 與換行保留
$spb = Join-Path $cdir 'withbom.json'
[IO.File]::WriteAllText($spb, "{`n  `"x`": 1`n}`n", (New-Object System.Text.UTF8Encoding($true)))
$r = Set-ClaudeSettingBool -Key $kb -Value $true -Path $spb
$bytes = [IO.File]::ReadAllBytes($spb)
Assert-True ($r.ok -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) '原本有 BOM：保留 BOM'
Assert-True (-not ([Text.Encoding]::UTF8.GetString($bytes).Contains("`r"))) '原本是 LF：維持 LF'
# 不合法 → 不動
$spi = Join-Path $cdir 'bad.json'
$badText = '{"a": 1,}'
[IO.File]::WriteAllText($spi, $badText)
$r = Set-ClaudeSettingBool -Key $kb -Value $true -Path $spi
Assert-True (-not $r.ok -and $r.reason) '不合法：回報原因'
Assert-Eq ([IO.File]::ReadAllText($spi)) $badText '不合法：原檔不動'
Assert-Eq (Get-ClaudeSettingBool -Key $kb -Path $spi) 'invalid' '不合法：回報 invalid'
# 不存在 → 建立
$spn = Join-Path $cdir 'sub\new.json'
$r = Set-ClaudeSettingBool -Key $kb -Value $true -Path $spn
Assert-True ($r.ok -and $r.changed -and (Get-ClaudeSettingBool -Key $kb -Path $spn) -eq 'true') '不存在：建立只含這個鍵的檔'
Assert-Eq (Get-ClaudeSettingBool -Key $kb -Path (Join-Path $cdir 'none.json')) 'nofile' 'nofile'
# 符號連結 → 不動
if (-not $isWin) {
    $real = Join-Path $cdir 'real.json'
    [IO.File]::WriteAllText($real, '{"a":1}')
    $lnk = Join-Path $cdir 'link.json'
    $made = $false
    try { New-Item -ItemType SymbolicLink -Path $lnk -Target $real | Out-Null; $made = $true } catch { }
    if ($made) {
        $r = Set-ClaudeSettingBool -Key $kb -Value $true -Path $lnk
        Assert-True (-not $r.ok -and $r.reason -match '符號連結') '符號連結：不自動修改'
        Assert-Eq ([IO.File]::ReadAllText($real)) '{"a":1}' '符號連結：目標檔不動'
    }
}

Section 'Write-TextAtomic -NoDeleteFallback'
$dstDir = Join-Path $tmp 'dstdir'
New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $dstDir 'keep.txt'), 'x')
$threw = $false
try { Write-TextAtomic -Path $dstDir -Text 'hello' -NoDeleteFallback } catch { $threw = $true }
Assert-True $threw '替換失敗要丟例外'
Assert-True (Test-Path -LiteralPath (Join-Path $dstDir 'keep.txt')) '原檔原封不動（沒有刪掉再搬）'
Assert-True (-not (Test-Path -LiteralPath ($dstDir + '.tmp'))) '暫存檔已清掉'

Section 'Test-JsonFileValid（無 helper 時）'
$jf = Join-Path $tmp 'jv'
New-Item -ItemType Directory -Path $jf -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $jf 'ok.json'), '{"a":1,"b":{"c":2}}')
[IO.File]::WriteAllText((Join-Path $jf 'trunc.json'), '{"a":1,"b":{"c":')
[IO.File]::WriteAllText((Join-Path $jf 'empty.json'), '')
$v = Test-JsonFileValid (Join-Path $jf 'ok.json')
Assert-True ($v.state -eq 'ok' -and $v.keys -eq 2) '完整 JSON'
$v = Test-JsonFileValid (Join-Path $jf 'trunc.json')
Assert-True ($v.state -eq 'invalid' -and $v.truncated) '被截斷'
$v = Test-JsonFileValid (Join-Path $jf 'empty.json')
Assert-True ($v.state -eq 'invalid' -and $v.truncated) '空檔案算損毀'
Assert-Eq (Test-JsonFileValid (Join-Path $jf 'none.json')).state 'absent' '不存在'

Section 'Invoke-Helper：無法執行時回報 -2'
Assert-Eq (Invoke-Helper -Arguments @('selftest') -TimeoutSec 5) -1 'helper 不存在 → -1'
if (-not $isWin) {
    [IO.File]::WriteAllText($Script:P.Helper, 'not an executable')
    Assert-Eq (Invoke-Helper -Arguments @('selftest') -TimeoutSec 5) -2 '無法啟動 → -2'
    Assert-True ($Script:HelperError.Length -gt 0) '保留錯誤原因'
    Remove-Item -LiteralPath $Script:P.Helper -Force
}

Section '程序身分比對（防止 PID 被重用時誤殺）'
$me = Get-Process -Id $PID
$t0 = [DateTime]$me.StartTime
Assert-True (Test-ProcIdentity -ProcId $PID -Created $t0) '啟動時間吻合'
Assert-True (-not (Test-ProcIdentity -ProcId $PID -Created $t0.AddMinutes(-3))) '啟動時間差很多 → 不是同一個'
Assert-True (-not (Test-ProcIdentity -ProcId $PID -Created $null)) '沒有建立時間 → 不動'
Assert-True (-not (Test-ProcIdentity -ProcId 999999 -Created $t0)) '程序不存在'
Assert-True (-not (Test-ProcIdentity -ProcId 0 -Created $t0)) 'PID 0'
$unix0 = [DateTimeOffset]::new($t0.ToUniversalTime()).ToUnixTimeSeconds()
Assert-True (Test-ProcStartedUnix -ProcId $PID -Unix $unix0) 'Unix 秒版本：吻合'
Assert-True (-not (Test-ProcStartedUnix -ProcId $PID -Unix ($unix0 - 3600))) 'Unix 秒版本：不吻合'
Assert-True (-not (Test-ProcStartedUnix -ProcId $PID -Unix 0)) 'Unix 秒版本：沒有記錄 → 不動'

Section 'Desktop 程序辨識：CLI 的 claude.exe 不是 Desktop'
$tc = Get-Date
$snapD = @{
    10 = [pscustomobject]@{ Pid = 10; Ppid = 1; Name = 'claude.exe'; Path = 'C:\Users\me\.local\bin\claude.exe'; Cmd = 'claude remote-control'; Created = $tc }
    20 = [pscustomobject]@{ Pid = 20; Ppid = 1; Name = 'claude.exe'; Path = 'C:\Users\me\AppData\Local\AnthropicClaude\app-1.0.0\claude.exe'; Cmd = '"claude.exe"'; Created = $tc }
    21 = [pscustomobject]@{ Pid = 21; Ppid = 20; Name = 'claude.exe'; Path = 'C:\Users\me\AppData\Local\AnthropicClaude\app-1.0.0\claude.exe'; Cmd = 'claude.exe --type=renderer'; Created = $tc.AddSeconds(1) }
    30 = [pscustomobject]@{ Pid = 30; Ppid = 1; Name = 'claude.exe'; Path = 'C:\Users\me\AppData\Local\AnthropicClaude\app-1.0.00\claude.exe'; Cmd = '"claude.exe"'; Created = $tc }
}
$f = Find-DesktopProcs -Snap $snapD -Inst @{ Root = '' }
Assert-True ($null -eq $f.Main -and @($f.All).Count -eq 0) '沒有安裝路徑：什麼都不認'
$f = Find-DesktopProcs -Snap $snapD -Inst @{ Root = 'C:\Users\me\AppData\Local\AnthropicClaude\app-1.0.0' }
Assert-Eq $f.Main.Pid 20 '只認安裝目錄下的主程序'
Assert-Eq (@($f.All | ForEach-Object { $_.Pid } | Sort-Object) -join ',') '20,21' '同名前綴的資料夾（app-1.0.00）不算'

Section 'Stop-Desktop -Hard：只結束身分確認的程序'
& {
$Script:Killed = New-Object System.Collections.ArrayList
$Script:TmpSnap = $null
function Get-ProcSnapshot { return $Script:TmpSnap }
function Stop-PidTree { param([int]$ProcId, [switch]$Force) [void]$Script:Killed.Add($ProcId) }
$t0 = Get-Date
$Script:TmpSnap = @{
    100 = [pscustomobject]@{ Pid = 100; Ppid = 1; Name = 'claude.exe'; Path = 'C:\App\claude.exe'; Cmd = '"claude.exe"'; Created = $t0 }
    101 = [pscustomobject]@{ Pid = 101; Ppid = 1; Name = 'notepad.exe'; Path = 'C:\Windows\notepad.exe'; Cmd = 'notepad'; Created = $t0.AddHours(2) }
    200 = [pscustomobject]@{ Pid = 200; Ppid = 1; Name = 'claude.exe'; Path = 'C:\App\claude.exe'; Cmd = '"claude.exe"'; Created = $t0 }
    201 = [pscustomobject]@{ Pid = 201; Ppid = 200; Name = 'helper.exe'; Path = 'C:\App\helper.exe'; Cmd = 'helper'; Created = $t0.AddSeconds(2) }
    300 = [pscustomobject]@{ Pid = 300; Ppid = 1; Name = 'claude.exe'; Path = 'C:\Users\me\.local\bin\claude.exe'; Cmd = 'claude remote-control'; Created = $t0 }
}
$Script:Cfg.Desktop.Services = @()
$facts = @{ Running = $false; Main = $null; Pids = @(100, 101); PidCreated = @{ 100 = $t0; 101 = $t0 }; Inst = @{ Root = 'C:\App' } }
Stop-Desktop -Facts $facts -SkipIdle -Hard -Why 'test'
$killed = @($Script:Killed | Sort-Object)
Assert-True ($killed -contains 100) '原本的 Desktop 程序（建立時間吻合）會結束'
Assert-True (-not ($killed -contains 101)) 'PID 被別的程式重用（建立時間不同）→ 不動'
Assert-True (($killed -contains 200) -and ($killed -contains 201)) '安裝目錄下的 claude.exe 與其子孫會結束'
Assert-True (-not ($killed -contains 300)) 'CLI 的 claude.exe 絕不動'
}
Reset-Env

Section 'RC 啟動延遲'
Assert-Eq (Get-RcStartDelaySec 'main') 30 'main 最先'
$delays = @('a', 'demo', 'work', 'zz', 'proj-1') | ForEach-Object { Get-RcStartDelaySec $_ }
Assert-True (@($delays | Where-Object { $_ -lt 40 -or $_ -gt 90 -or $_ % 10 -ne 0 }).Count -eq 0) '其他伺服器 40～90 秒'
Assert-Eq (Get-RcStartDelaySec 'demo') (Get-RcStartDelaySec 'demo') '同名固定'

Section '指令名稱（v0.3）'
foreach ($c in @('check', 'debug', 'debug-on', 'debug-off')) { Assert-Eq (ConvertFrom-CommandName $c).Cmd $c "指令 $c" }
Assert-Eq (ConvertFrom-CommandName '檢查').Cmd 'check' '別名：檢查'
Assert-Eq (ConvertFrom-CommandName '除錯.txt').Cmd 'debug' '別名：除錯'
Assert-Eq (ConvertFrom-CommandName 'check@tok').Token 'tok' 'check 也支援 token'

Section 'Protect-Text 遮蔽'
$env:USERNAME = 'alice'
$Script:Cfg.Remote.Token = 'hunter2abc'
$s1 = Protect-Text 'key=sk-ant-api03-ABCDEFGH12345678 end'
Assert-True ($s1 -notmatch 'ABCDEFGH12345678') 'sk-ant 金鑰'
$s1 = Protect-Text 'Authorization: Bearer abcdefghijklmnopqrstuvwx'
Assert-True ($s1 -notmatch 'abcdefghijklmnopqrstuvwx') 'Bearer 憑證'
$s1 = Protect-Text 'contact bob.smith+x@example.co.uk now'
Assert-True ($s1 -match '<email>' -and $s1 -notmatch 'example') 'email'
$s1 = Protect-Text '{"accessToken": "abc123xyz", "n": 1}'
Assert-True ($s1 -notmatch 'abc123xyz' -and $s1 -match '"n": 1') 'JSON token 欄位（其他欄位不受影響）'
$s1 = Protect-Text "Token=secretvalue99`nPASSWORD: p@ss"
Assert-True ($s1 -notmatch 'secretvalue99' -and $s1 -notmatch 'p@ss') '環境變數式的 token／password'
$s1 = Protect-Text 'org 123e4567-e89b-12d3-a456-426614174000 end'
Assert-True ($s1 -match '<uuid>') 'UUID'
$s1 = Protect-Text 'proxy http://user:pa55@proxy.local:8080/x'
Assert-True ($s1 -notmatch 'pa55' -and $s1 -match 'proxy\.local') 'Proxy 帳密'
$s1 = Protect-Text 'file hunter2abc-restart'
Assert-True ($s1 -notmatch 'hunter2abc') '遠端指令 token 本身'
$url = 'https://claude.ai/code/session_01ABCDEFGHIJKLMN'
Assert-True ((Protect-Text $url) -notmatch 'ABCDEFGHIJKLMN') 'Share：會話網址遮蔽'
Assert-True ((Protect-Text $url -Level Sync) -match 'ABCDEFGHIJKLMN') 'Sync：會話網址保留'
$p1 = 'C:\Users\alice\AppData\Local\ClaudeGuard\logs  C:\\Users\\alice\\x  /home/alice/x'
$s1 = Protect-Text $p1
Assert-True ($s1 -notmatch 'alice') 'Share：使用者名稱（含 JSON 跳脫與 Unix 路徑）'
Assert-True ($s1 -match 'ClaudeGuard\\logs') 'Share：其餘路徑保留'
Assert-True ((Protect-Text $p1 -Level Sync) -match 'alice') 'Sync：路徑保留'
Assert-True ((Protect-Text 'host TESTPC ok') -match '<pc>') 'Share：電腦名稱'
Assert-True ((Protect-Text 'host TESTPCX ok') -match 'TESTPCX') '電腦名稱只比對完整單字'
Assert-True ((Protect-Text 'host TESTPC ok' -Level Sync) -match 'TESTPC ok') 'Sync：電腦名稱保留'
$plain = "RC main 運作中 pid 1234　2 條對外連線　連線 api.anthropic.com:443 成功（35 ms）　2026-10-15 12:00:00"
Assert-Eq (Protect-Text $plain) $plain '一般文字不受影響'
Assert-Eq (Protect-Text '') '' '空字串'
$Script:Cfg.Remote.Token = ''
Remove-Item Env:\USERNAME -ErrorAction SilentlyContinue
Reset-Env

# 真實函式（下面的假函式組會把它換掉，所以放在前面）：曾經回傳「包著空陣列的陣列」，@() 之後永遠有 1 項，檢查報告就多出「待重新啟動 System.Object[]」
Section 'Get-PendingReboot（真實函式）'
if (-not $isWin) {
    Assert-Eq @(Get-PendingReboot).Count 0 'Get-PendingReboot：沒有待重開機時是空的（不是包著空陣列的陣列）'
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
$sentMsg = [string]$Script:SentArgs[([array]::IndexOf($Script:SentArgs, '-p') + 1)]
Assert-True ($sentMsg -match '連線測試' -and $sentMsg -notmatch '寫入檔案' -and $sentMsg -notmatch '\.pong') '預設（非免核准）模式：只要求回覆 OK，不要求寫檔（避免手機每次跳出核准）'
Assert-True ($e.why -notmatch '檔案回覆') '非免核准：說明不提檔案回覆'
$Script:Cfg.Rc.DefaultPermissionMode = 'bypassPermissions'
$e = Invoke-RcE2E -Srv $e2eSrv -Cli 'C:\fake\claude.exe'
$sentMsg = [string]$Script:SentArgs[([array]::IndexOf($Script:SentArgs, '-p') + 1)]
Assert-True ($sentMsg -match '寫入檔案' -and $sentMsg -match '\.pong') '免核准模式：要求把測試碼寫進回覆檔'
Assert-True ($e.ok -eq $true -and $e.why -match '未收到檔案回覆') '免核准：只送達也通過，說明沒有檔案回覆'
$Script:Cfg.Rc.DefaultPermissionMode = 'default'
$e2eSrv.PermissionMode = 'bypassPermissions'
$e = Invoke-RcE2E -Srv $e2eSrv -Cli 'C:\fake\claude.exe'
$sentMsg = [string]$Script:SentArgs[([array]::IndexOf($Script:SentArgs, '-p') + 1)]
Assert-True ($sentMsg -match '寫入檔案') '伺服器自己設為免核准：同樣要求寫檔'
$e2eSrv.PermissionMode = ''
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

# ════════════════════════════════════════════════════════════ v0.3：檢查、自動修復、除錯包（使用假函式）
# 整段放在子範圍：這裡定義的假函式只在區塊內有效，結束後自動消失，不影響其他測試
& {
$Script:FakeHelperCode = 0

# 模擬 hiddenrun：jsoncheck（0 完整／1 不合法）與 selftest
function Invoke-Helper {
    param([string[]]$Arguments, [int]$TimeoutSec = 60)
    $a = @($Arguments)
    if ($a[0] -eq 'jsoncheck') {
        $out = ''
        for ($i = 2; $i -lt $a.Count - 1; $i++) { if ($a[$i] -eq '--out') { $out = $a[$i + 1] } }
        $txt = [IO.File]::ReadAllText($a[1])
        $code = 0
        $msg = ''
        try {
            $j = ConvertFrom-Json -InputObject $txt -ErrorAction Stop
            $msg = 'ok root=object keys=' + @($j.PSObject.Properties).Count + ' bytes=' + $txt.Length
        }
        catch {
            $code = 1
            $tt = $txt.Trim()
            if ($tt.Length -eq 0 -or $tt[$tt.Length - 1] -ne '}') { $msg = 'unexpected end of input' } else { $msg = 'unexpected character' }
        }
        if ($out) { [IO.File]::WriteAllText($out, $msg) }
        return $code
    }
    return $Script:FakeHelperCode
}
function Get-CliVersion { param([string]$Cli) return $Script:FakeCliVer }
function Get-Cli { param([switch]$Refresh) return $Script:FakeCliPath }
function Get-AuthStatus { param($Cli) return $Script:FakeAuth }
function Test-Internet { return $Script:FakeInternet }
function Get-Service { param($Name, $ErrorAction) return $null }
function Get-PendingReboot { return @() }
function Get-AutoLogonInfo { return @{ Enabled = $false; User = '' } }
function Get-ScheduledTask { param($TaskName, $ErrorAction) return $Script:FakeTasks[$TaskName] }
function Get-ScheduledTaskInfo { param($TaskName, $ErrorAction) return $Script:FakeTaskInfo[$TaskName] }
function Get-SleepTimeouts { return $Script:FakeSleep }
function Test-HasBattery { return $Script:FakeBattery }
function Enter-GuardMutex { param([int]$WaitSec = 0) if ($Script:Acquire) { return [pscustomobject]@{ Fake = $true } } return $null }
function Exit-GuardMutex { param($M) }

# 每組測試開始時呼叫：RC 與 Desktop 的假環境，加上這一批的假資料
function Reset-Check {
    Reset-Rc
    $Script:FakeHelperCode = 0
    $Script:FakeSleep = @{ AcSec = 0; DcSec = 900 }
    $Script:FakeBattery = $false
    $Script:FakeAuth = @{ ok = $true; method = 'claude.ai'; text = '' }
    $Script:FakeCliPath = 'C:\fake\claude.exe'
    $Script:FakeInternet = $true
    $Script:FakeTasks = @{}
    $Script:FakeTaskInfo = @{}
    $Script:Acquire = $true
    $Script:FakeFacts = New-Facts -Running $true
}
function Find-Item {
    param([object[]]$Items, [string]$Name, [string]$Group = '')
    foreach ($i in @($Items)) { if ($i.Name -eq $Name -and (-not $Group -or $i.Group -eq $Group)) { return $i } }
    return $null
}
function Write-Utf8 {
    param([string]$Path, [string]$Text)
    $d = Split-Path -Parent $Path
    if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
function New-FakeTask {
    param([string]$Name, [string]$State = 'Ready', [string]$Interval = '', [string]$Exe = '', [bool]$NoBattery = $false)
    if (-not $Exe) { $Exe = $Script:P.Helper }
    return [pscustomobject]@{
        TaskName = $Name; State = $State
        Actions = @([pscustomobject]@{ Execute = $Exe })
        Triggers = @([pscustomobject]@{ Repetition = [pscustomobject]@{ Interval = $Interval } })
        Settings = [pscustomobject]@{ DisallowStartIfOnBatteries = $NoBattery; StopIfGoingOnBatteries = $false }
    }
}
function Set-FakeTasks {
    $Script:FakeTasks = @{
        'ClaudeGuard-Patrol' = (New-FakeTask 'ClaudeGuard-Patrol' -Interval 'PT20M')
        'ClaudeGuard-Event' = (New-FakeTask 'ClaudeGuard-Event')
        'ClaudeGuard-Gate' = (New-FakeTask 'ClaudeGuard-Gate' -Interval 'PT1M')
        'ClaudeGuard-Crash' = (New-FakeTask 'ClaudeGuard-Crash')
        'ClaudeGuard-RC-main' = (New-FakeTask 'ClaudeGuard-RC-main')
    }
    $Script:FakeTaskInfo = @{}
    foreach ($n in @($Script:FakeTasks.Keys)) {
        $Script:FakeTaskInfo[$n] = [pscustomobject]@{ LastRunTime = (Get-Date).AddMinutes(-5); LastTaskResult = 0; NextRunTime = (Get-Date).AddMinutes(15) }
    }
}

# ── 小工具 ──────────────────────────────────────────────────────────────
Section '檢查：小工具'
Assert-Eq (Format-SleepSec 0) '從不' 'Format-SleepSec 0'
Assert-Eq (Format-SleepSec 30) '30 秒' 'Format-SleepSec 秒'
Assert-Eq (Format-SleepSec 1800) '30 分鐘' 'Format-SleepSec 分鐘'
Assert-Eq (Format-TaskResult 0) '成功' '工作結果：成功'
Assert-Eq (Format-TaskResult 267009) '執行中' '工作結果：執行中'
Assert-Eq (Format-TaskResult 267011) '尚未執行過' '工作結果：尚未執行過'
Assert-True ((Format-TaskResult ([int64](-2147020576))) -match '^0x8007') '工作結果：負數轉成 0x 開頭的十六進位'
Assert-Eq (Get-FixIdForProblem 'trust') 'firstrun' 'trust → firstrun'
Assert-Eq (Get-FixIdForProblem 'consent') 'firstrun' 'consent → firstrun'
Assert-Eq (Get-FixIdForProblem 'login') 'login' 'login → login'
Assert-Eq (Get-FixIdForProblem 'account') 'relogin' 'account → relogin'
Assert-Eq (Get-FixIdForProblem 'bypass') 'bypass' 'bypass → bypass'
Assert-Eq (Get-FixIdForProblem 'trusted-device') '' '受信任裝置：沒有自動處理'
Assert-Eq (Get-FixIdForProblem 'policy') '' '組織政策：沒有自動處理'
Reset-Check
Assert-Eq (Get-RcEffectivePermMode @{ PermissionMode = '' }) 'default' '預設權限模式'
Assert-Eq (Get-RcEffectivePermMode @{ PermissionMode = 'plan' }) 'plan' '伺服器自己的權限模式優先'
$sf = Join-Path (Join-Path $tmp 'facts') 'settings.json'
Write-Utf8 $sf '{"env": {"ANTHROPIC_API_KEY": "k", "ANTHROPIC_BASE_URL": "https://x.example"}, "apiKeyHelper": "echo k", "disableRemoteControl": true, "permissions": {"disableBypassPermissionsMode": "disable"}}'
$fx = Get-ClaudeSettingsFacts $sf
Assert-True ($fx.Exists -and $fx.Valid) 'facts：存在且合法'
Assert-Eq (($fx.EnvNames | Sort-Object) -join ',') 'ANTHROPIC_API_KEY,ANTHROPIC_BASE_URL' 'facts：env 變數名稱'
Assert-Eq $fx.EnvBaseUrl 'https://x.example' 'facts：BASE_URL'
Assert-True ($fx.ApiKeyHelper -and $fx.DisableRc -and $fx.DisableBypass) 'facts：apiKeyHelper／disableRemoteControl／禁用免核准'
Write-Utf8 $sf '{"apiKeyHelper": "  ", "disableRemoteControl": false}'
$fx = Get-ClaudeSettingsFacts $sf
Assert-True ($fx.Valid -and -not $fx.ApiKeyHelper -and -not $fx.DisableRc) 'facts：空白的 apiKeyHelper、false 的 disableRemoteControl 不算'
Write-Utf8 $sf '{"a": '
$fx = Get-ClaudeSettingsFacts $sf
Assert-True ($fx.Exists -and -not $fx.Valid -and $fx.Error) 'facts：壞掉的檔案'
Assert-True (-not (Get-ClaudeSettingsFacts (Join-Path (Join-Path $tmp 'facts') 'none.json')).Exists) 'facts：不存在'
Remove-Item -LiteralPath (Join-Path $tmp 'facts') -Recurse -Force

# ── 安裝 ────────────────────────────────────────────────────────────────
Section '檢查：安裝'
Reset-Check
$items = @(Get-CheckInstall)
Assert-Eq (Find-Item $items 'hiddenrun.exe').Level 'PASS' 'helper 自我測試通過'
Assert-Eq (Find-Item $items 'guard.json').Level 'INFO' '沒有 guard.json：使用預設值'
Assert-Eq (Find-Item $items 'ClaudeGuard').Level 'FAIL' '還沒安裝（找不到 guard.ps1）'
Write-Utf8 (Join-Path $tmp 'guard.ps1') '# fake'
Assert-Eq (Find-Item @(Get-CheckInstall) 'ClaudeGuard').Level 'PASS' '有 guard.ps1'
Remove-Item -LiteralPath (Join-Path $tmp 'guard.ps1') -Force
$Script:FakeHelperCode = -2
$Script:HelperError = 'blocked by AV'
$it = Find-Item @(Get-CheckInstall) 'hiddenrun.exe'
Assert-True ($it.Level -eq 'FAIL' -and $it.FixId -eq 'helper' -and $it.Detail -match 'blocked by AV') 'helper 無法執行：FAIL，可自動修復，附原因'
$Script:FakeHelperCode = 3
$it = Find-Item @(Get-CheckInstall) 'hiddenrun.exe'
Assert-True ($it.Level -eq 'FAIL' -and $it.FixId -eq 'helper' -and $it.Detail -match '3') 'helper 自我測試失敗'
$Script:FakeHelperCode = 0
Remove-Item -LiteralPath $Script:P.Helper -Force
$it = Find-Item @(Get-CheckInstall) 'hiddenrun.exe'
Assert-True ($it.Level -eq 'FAIL' -and $it.FixId -eq 'helper') 'helper 不存在'
Reset-Check
Write-Utf8 $Script:P.Config '{"SyncDir": ""}'
Assert-Eq (Find-Item @(Get-CheckInstall) 'guard.json').Level 'PASS' 'guard.json 正常'
$Script:ConfigProblems = @('guard.json 解析失敗')
Assert-Eq (Find-Item @(Get-CheckInstall) 'guard.json').Level 'FAIL' 'guard.json 有問題'
Remove-Item -LiteralPath $Script:P.Config -Force

# ── 設定 ────────────────────────────────────────────────────────────────
Section '檢查：設定'
Reset-Check
$Script:Cfg.Rc.Servers = @(@{ Name = 'main'; Dir = $env:USERPROFILE }, @{ Name = 'two'; Dir = (Join-Path $tmp 'shared') }, @{ Name = 'three'; Dir = (Join-Path $tmp 'shared') }, @{ Name = 'Bad Name'; Dir = 'x' })
$items = @(Get-CheckConfig)
Assert-Eq (Find-Item $items 'RC main 資料夾').Level 'FAIL' '伺服器資料夾是主目錄'
Assert-Eq (Find-Item $items 'RC two 資料夾').Level 'INFO' '資料夾尚未建立'
Assert-Eq (Find-Item $items 'RC three 資料夾').Level 'FAIL' '兩台共用同一資料夾'
Assert-Eq (Find-Item $items 'RC 伺服器名稱').Level 'WARN' '名稱不合法而被略過'
New-Item -ItemType Directory -Path (Join-Path $tmp 'shared') -Force | Out-Null
$Script:Cfg.Rc.Servers = @(@{ Name = 'two'; Dir = (Join-Path $tmp 'shared') })
Assert-Eq (Find-Item @(Get-CheckConfig) 'RC two 資料夾').Level 'PASS' '資料夾存在'
Remove-Item -LiteralPath (Join-Path $tmp 'shared') -Recurse -Force
Reset-Check
$Script:State.guard.paused = $true
$Script:DryRunEffective = $true
$items = @(Get-CheckConfig)
Assert-Eq (Find-Item $items '守護').FixId 'resume' '暫停：可自動恢復'
Assert-Eq (Find-Item $items 'DryRun').Level 'WARN' 'DryRun 警告'
Reset-Check
Assert-Eq (Find-Item @(Get-CheckConfig) '雲端同步資料夾').Level 'INFO' '未設定同步資料夾'
$Script:Cfg.SyncDir = Join-Path $tmp 'nosuchdir'
Assert-Eq (Find-Item @(Get-CheckConfig) '雲端同步資料夾').Level 'WARN' '同步資料夾不存在'
$Script:Cfg.SyncDir = Join-Path $tmp 'sync'
New-Item -ItemType Directory -Path $Script:Cfg.SyncDir -Force | Out-Null
$Script:P.SyncHost = Join-Path $Script:Cfg.SyncDir 'TESTPC'
Assert-Eq (Find-Item @(Get-CheckConfig) '雲端同步資料夾').Level 'PASS' '同步資料夾可寫入'
Assert-Eq @(Get-ChildItem -LiteralPath $Script:P.SyncHost -Force | Where-Object { $_.Name -like '.cg-write-test*' }).Count 0 '測試用檔案已清掉'
Remove-Item -LiteralPath $Script:Cfg.SyncDir -Recurse -Force
Reset-Check
$Script:Cfg.Rc.Enabled = $false
Assert-Eq (Find-Item @(Get-CheckConfig) 'Remote Control').Level 'SKIP' 'RC 停用時略過'

# ── CLI 與擋住 RC 的設定 ────────────────────────────────────────────────
Section '檢查：CLI 與擋住 RC 的設定'
Reset-Check
$spath = Get-ClaudeSettingsPath
$mainDir = (Get-RcServers | Select-Object -First 1).Dir
$projLocal = Join-Path (Join-Path $mainDir '.claude') 'settings.local.json'
Remove-Item -LiteralPath $spath -Force -ErrorAction SilentlyContinue
$items = @(Get-CheckCli)
Assert-Eq (Find-Item $items 'CLI').Level 'PASS' 'CLI 版本'
Assert-Eq (Find-Item $items '登入').Level 'PASS' '登入'
Assert-Eq (Find-Item $items '擋住 RC 的設定').Level 'PASS' '沒有設定檔：沒問題'
Write-Utf8 $spath '{"env": {"ANTHROPIC_API_KEY": "x", "FOO": "1"}, "model": "opus"}'
$it = Find-Item @(Get-CheckCli) '擋住 RC 的設定'
Assert-True ($it.Level -eq 'FAIL' -and $it.Detail -match 'ANTHROPIC_API_KEY' -and $it.Detail -notmatch 'FOO') 'env 設了 API 金鑰'
Write-Utf8 $spath '{"env": {"ANTHROPIC_BASE_URL": "https://api.anthropic.com/"}}'
Assert-Eq (Find-Item @(Get-CheckCli) '擋住 RC 的設定').Level 'PASS' 'BASE_URL 是官方網址：沒問題'
Write-Utf8 $spath '{"env": {"ANTHROPIC_BASE_URL": "https://proxy.example.com"}}'
Assert-Eq (Find-Item @(Get-CheckCli) '擋住 RC 的設定').Level 'FAIL' 'BASE_URL 是其他網址'
Write-Utf8 $spath '{"apiKeyHelper": "echo key"}'
Assert-Eq (Find-Item @(Get-CheckCli) '擋住 RC 的設定').Level 'FAIL' 'apiKeyHelper'
Write-Utf8 $spath '{"disableRemoteControl": true}'
Assert-Eq (Find-Item @(Get-CheckCli) '擋住 RC 的設定').Level 'FAIL' 'disableRemoteControl'
Write-Utf8 $spath '{"disableRemoteControl": false}'
Assert-Eq (Find-Item @(Get-CheckCli) '擋住 RC 的設定').Level 'PASS' 'disableRemoteControl=false 沒問題'
Write-Utf8 $spath '{}'
Write-Utf8 $projLocal '{"env": {"CLAUDE_CODE_USE_BEDROCK": "1"}}'
$it = Find-Item @(Get-CheckCli) '擋住 RC 的設定'
Assert-True ($it.Level -eq 'FAIL' -and $it.Detail -match 'CLAUDE_CODE_USE_BEDROCK') '專案層級設定也會檢查'
Remove-Item -LiteralPath (Split-Path -Parent $projLocal) -Recurse -Force
Write-Utf8 $spath '{"env": {"DO_NOT_TRACK": "1"}}'
$Script:FakeCliVer = '2.1.100'
Assert-Eq (Find-Item @(Get-CheckCli) 'DISABLE_TELEMETRY／DO_NOT_TRACK').Level 'WARN' 'DO_NOT_TRACK 配舊版 CLI'
$Script:FakeCliVer = '2.1.290'
Assert-True ($null -eq (Find-Item @(Get-CheckCli) 'DISABLE_TELEMETRY／DO_NOT_TRACK')) 'DO_NOT_TRACK 配新版 CLI：沒問題'
Remove-Item -LiteralPath $spath -Force
$Script:FakeCliVer = ''
$it = Find-Item @(Get-CheckCli) 'CLI'
Assert-True ($it.Level -eq 'FAIL' -and $it.FixId -eq 'cli') '執行 CLI 沒有版本資訊'
$Script:FakeCliVer = '2.1.290'
$Script:FakeAuth = @{ ok = $false; method = 'api-key'; text = 'Not logged in' }
$it = Find-Item @(Get-CheckCli) '登入'
Assert-True ($it.Level -eq 'FAIL' -and $it.FixId -eq 'login') '未以 claude.ai 登入'
$Script:FakeAuth = @{ ok = $null; method = ''; text = '' }
Assert-Eq (Find-Item @(Get-CheckCli) '登入').Level 'SKIP' '沒有 auth status 指令'
$Script:FakeCliPath = ''
$it = Find-Item @(Get-CheckCli) 'CLI'
Assert-True ($it.Level -eq 'FAIL' -and $it.FixId -eq 'cli') '找不到 CLI：可自動安裝'

# ── Claude 檔案（唯讀）────────────────────────────────────────────────────
Section '檢查：Claude 檔案（唯讀）'
Reset-Check
$cj = Join-Path $env:USERPROFILE '.claude.json'
$cs = Get-ClaudeSettingsPath
$cd = Get-DesktopConfigPath
foreach ($f in @($cj, $cs, $cd)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
Remove-Item -LiteralPath (Get-ConfigBackupDir) -Recurse -Force -ErrorAction SilentlyContinue
$items = @(Get-CheckClaudeFiles)
Assert-Eq (Find-Item $items '~/.claude.json').Level 'INFO' '不存在是正常的'
Write-Utf8 $cj '{"projects": {"C:\\a": {"x": 1}}, "numStartups": 5}'
Write-Utf8 $cs "{`n  `"model`": `"opus`"`n}`n"
Write-Utf8 $cd '{"mcpServers": {'
$before = @{ cj = [IO.File]::ReadAllText($cj); cs = [IO.File]::ReadAllText($cs); cd = [IO.File]::ReadAllText($cd) }
$items = @(Get-CheckClaudeFiles)
Assert-Eq (Find-Item $items '~/.claude.json').Level 'PASS' '.claude.json 完整'
$it = Find-Item $items 'Desktop 設定檔'
Assert-True ($it.Level -eq 'FAIL' -and $it.Detail -match '不完整') '被截斷的設定檔：FAIL'
Assert-True ($it.Hint -notmatch '最近完好的備份') '沒有完好備份時不亂指'
$lg = Join-Path (Get-ConfigBackupDir) 'claude.json.lastgood'
Assert-True (Test-Path -LiteralPath $lg) '完整的檔案留最近完好備份'
Assert-Eq ([IO.File]::ReadAllText($lg)) $before.cj '備份內容 = 原檔'
Assert-True (-not (Test-Path -LiteralPath (Join-Path (Get-ConfigBackupDir) 'claude_desktop_config.json.lastgood'))) '損毀的檔案不拿來當備份'
Assert-True ($Script:Cfg.Check.KeepLastGood -eq $true) 'Check.KeepLastGood 預設開啟'
$Script:Cfg.Check.KeepLastGood = $false
Remove-Item -LiteralPath (Get-ConfigBackupDir) -Recurse -Force -ErrorAction SilentlyContinue
[void](Get-CheckClaudeFiles)
Assert-True (-not (Test-Path -LiteralPath (Join-Path (Get-ConfigBackupDir) 'claude.json.lastgood'))) 'Check.KeepLastGood=false：不留備份複本'
Assert-Eq ([IO.File]::ReadAllText($cj)) $before.cj '關閉備份後仍不動 .claude.json'
$Script:Cfg.Check.KeepLastGood = $true
Assert-Eq ([IO.File]::ReadAllText($cj)) $before.cj '檢查沒有改動 .claude.json'
Assert-Eq ([IO.File]::ReadAllText($cs)) $before.cs '檢查沒有改動 settings.json'
Assert-Eq ([IO.File]::ReadAllText($cd)) $before.cd '檢查沒有改動 Desktop 設定檔'
Write-Utf8 $cd '{"mcpServers": {}}'
[void](Get-CheckClaudeFiles)
Write-Utf8 $cd '{"mcpServers": {'
$it = Find-Item @(Get-CheckClaudeFiles) 'Desktop 設定檔'
Assert-True ($it.Level -eq 'FAIL' -and $it.Hint -match '最近完好的備份') '有完好備份時指出位置'
$Script:Cfg.Rc.DefaultPermissionMode = 'default'
Assert-Eq (Find-Item @(Get-CheckClaudeFiles) '免核准設定').Level 'SKIP' '沒有伺服器用免核准：略過'
$Script:Cfg.Rc.DefaultPermissionMode = 'bypassPermissions'
$it = Find-Item @(Get-CheckClaudeFiles) '免核准設定'
Assert-True ($it.Level -eq 'WARN' -and $it.FixId -eq 'bypass') '尚未設定免核准：可自動處理'
Write-Utf8 $cs '{"skipDangerousModePermissionPrompt": true}'
Assert-Eq (Find-Item @(Get-CheckClaudeFiles) '免核准設定').Level 'PASS' '已設定免核准'
Write-Utf8 $cs '{"skipDangerousModePermissionPrompt": true, "permissions": {"disableBypassPermissionsMode": "disable"}}'
Assert-Eq (Find-Item @(Get-CheckClaudeFiles) 'permissions.disableBypassPermissionsMode').Level 'WARN' '設定檔禁用了免核准'
Write-Utf8 $cs '{"skipDangerousModePermissionPrompt": '
Assert-Eq (Find-Item @(Get-CheckClaudeFiles) '免核准設定').Level 'FAIL' 'settings.json 壞掉：不代設'
Write-Utf8 $cs '{"skipDangerousModePermissionPrompt": "yes"}'
Assert-Eq (Find-Item @(Get-CheckClaudeFiles) '免核准設定').Level 'WARN' '值不是布林：請手動確認'
foreach ($f in @($cj, $cs, $cd)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }

# ── 排程工作 ────────────────────────────────────────────────────────────
Section '檢查：排程工作'
Reset-Check
Set-FakeTasks
$items = @(Get-CheckTasks)
Assert-True (@($items | Where-Object { $_.Level -ne 'PASS' }).Count -eq 0) '全部正常'
Assert-Eq $items.Count 5 '五項工作（巡檢、事件、閘門、當機、RC main）'
$Script:FakeTasks.Remove('ClaudeGuard-Patrol')
$it = Find-Item @(Get-CheckTasks) 'ClaudeGuard-Patrol'
Assert-True ($it.Level -eq 'FAIL' -and $it.FixId -eq 'tasks') '巡檢工作不存在：FAIL，可重新註冊'
Set-FakeTasks
$Script:FakeTasks.Remove('ClaudeGuard-Crash')
Assert-Eq (Find-Item @(Get-CheckTasks) 'ClaudeGuard-Crash').Level 'INFO' '當機觸發是選用的'
Set-FakeTasks
$Script:FakeTasks['ClaudeGuard-Patrol'] = (New-FakeTask 'ClaudeGuard-Patrol' -Interval '')
$it = Find-Item @(Get-CheckTasks) 'ClaudeGuard-Patrol'
Assert-True ($it.Level -eq 'FAIL' -and $it.Detail -match 'PT20M') '沒有重複間隔：FAIL（排程不會定時執行）'
Set-FakeTasks
$Script:FakeTasks['ClaudeGuard-Gate'] = (New-FakeTask 'ClaudeGuard-Gate' -State 'Disabled' -Interval 'PT1M')
Assert-Eq (Find-Item @(Get-CheckTasks) 'ClaudeGuard-Gate').Level 'FAIL' '工作被停用'
Set-FakeTasks
$Script:FakeTasks['ClaudeGuard-Event'] = (New-FakeTask 'ClaudeGuard-Event' -Exe 'C:\no\such\hiddenrun.exe')
$it = Find-Item @(Get-CheckTasks) 'ClaudeGuard-Event'
Assert-True ($it.Level -eq 'FAIL' -and $it.Detail -match '程式不存在') '工作指向不存在的程式'
Set-FakeTasks
$otherExe = Join-Path $tmp 'other.exe'
Write-Utf8 $otherExe 'x'
$Script:FakeTasks['ClaudeGuard-Event'] = (New-FakeTask 'ClaudeGuard-Event' -Exe $otherExe)
$it = Find-Item @(Get-CheckTasks) 'ClaudeGuard-Event'
Assert-True ($it.Level -eq 'WARN' -and $it.Detail -match '另一份安裝') '工作指向另一份安裝'
Remove-Item -LiteralPath $otherExe -Force
Set-FakeTasks
$Script:FakeTasks['ClaudeGuard-Event'] = (New-FakeTask 'ClaudeGuard-Event' -NoBattery $true)
Assert-Eq (Find-Item @(Get-CheckTasks) 'ClaudeGuard-Event').Level 'WARN' '使用電池時不啟動'
Set-FakeTasks
$Script:FakeTaskInfo['ClaudeGuard-Event'] = [pscustomobject]@{ LastRunTime = (Get-Date).AddMinutes(-5); LastTaskResult = 1; NextRunTime = $null }
Assert-Eq (Find-Item @(Get-CheckTasks) 'ClaudeGuard-Event').Level 'WARN' '上次結果異常'
$Script:FakeTaskInfo['ClaudeGuard-RC-main'] = [pscustomobject]@{ LastRunTime = (Get-Date).AddMinutes(-5); LastTaskResult = 1; NextRunTime = $null }
Assert-Eq (Find-Item @(Get-CheckTasks) 'ClaudeGuard-RC-main').Level 'PASS' 'RC 工作的結束碼不算（它會一直跑）'
Set-FakeTasks
$Script:FakeTaskInfo['ClaudeGuard-Patrol'] = [pscustomobject]@{ LastRunTime = (Get-Date).AddMinutes(-5); LastTaskResult = 0; NextRunTime = $null }
Assert-Eq (Find-Item @(Get-CheckTasks) 'ClaudeGuard-Patrol').Level 'WARN' '重複工作沒有下次執行時間'
Set-FakeTasks
$Script:FakeTaskInfo['ClaudeGuard-Patrol'] = [pscustomobject]@{ LastRunTime = [datetime]'1999-11-30'; LastTaskResult = 267011; NextRunTime = (Get-Date).AddMinutes(10) }
$it = Find-Item @(Get-CheckTasks) 'ClaudeGuard-Patrol'
Assert-True ($it.Level -eq 'PASS' -and $it.Detail -match '尚未執行過') '尚未執行過不算異常'

# ── Remote Control ───────────────────────────────────────────────────────
Section '檢查：Remote Control'
Reset-Check
$mainOut = Join-Path $Script:P.RcDir 'main.out.log'
$items = @(Get-CheckRc)
$it = Find-Item $items 'RC main'
Assert-True ($it.Level -eq 'PASS' -and $it.Detail -match '運作中') '正常運作'
Assert-Eq (Find-Item $items 'RC main 端對端測試').Level 'INFO' '還沒做過端對端測試'
(Get-SubDict $Script:State.rc 'main').sessionId = 'session_01ABCDEFGHIJKLMN'
Assert-True ((Find-Item @(Get-CheckRc) 'RC main 會話網址').Detail -match 'claude\.ai/code/session_01ABCDEFGHIJKLMN') '顯示會話網址'
(Get-SubDict $Script:State.rc 'main').e2e = @{ at = $Script:FakeNow - 60; ok = $true; why = '收到回覆' }
Assert-Eq (Find-Item @(Get-CheckRc) 'RC main 端對端測試').Level 'PASS' '端對端通過'
(Get-SubDict $Script:State.rc 'main').e2e = @{ at = $Script:FakeNow - 60; ok = $false; why = '沒有送達' }
Assert-Eq (Find-Item @(Get-CheckRc) 'RC main 端對端測試').Level 'WARN' '端對端失敗'
Reset-Check
$Script:FakeSupAlive = $false
$it = Find-Item @(Get-CheckRc) 'RC main'
Assert-True ($it.Level -eq 'FAIL' -and $it.FixId -eq 'rcstart' -and $it.Target -eq 'main') '監督程式沒在跑：FAIL，可自動啟動'
Reset-Check
$Script:FakeAlivePids = @()
$Script:FakeRun.state = 'backoff'
$it = Find-Item @(Get-CheckRc) 'RC main'
Assert-True ($it.Level -eq 'WARN' -and $it.FixId -eq 'loop') '子程序已結束、沒有已知原因：交給守護迴圈'
Write-Utf8 $mainOut "=== [start] 2026-10-15`nError: Workspace not trusted. Run claude in this directory`n"
$items = @(Get-CheckRc)
$it = Find-Item $items 'RC main 需要處理'
Assert-True ($it.Level -eq 'FAIL' -and $it.FixId -eq 'firstrun' -and $it.Target -eq 'main') '信任提問：可自動進行首次設定'
Assert-Eq (Find-Item $items 'RC main').Level 'FAIL' '有已知原因時：不再標成「稍候自動重試」'
Write-Utf8 $mainOut "=== [start] x`nYou must be logged in to use Remote Control.`n"
Assert-Eq (Find-Item @(Get-CheckRc) 'RC main 需要處理').FixId 'login' '登入失效 → login'
Write-Utf8 $mainOut "=== [start] x`nRemote Control isn't enabled for this account`n"
Assert-Eq (Find-Item @(Get-CheckRc) 'RC main 需要處理').FixId 'relogin' '帳號未開放 → relogin'
Write-Utf8 $mainOut "=== [start] x`nBypass permissions was requested at launch and ignored`n"
Assert-Eq (Find-Item @(Get-CheckRc) 'RC main 需要處理').FixId 'bypass' '免核准被忽略 → bypass'
Write-Utf8 $mainOut "=== [start] x`nYour organization requires Trusted Devices for Remote Control, but this device is not enrolled`n"
$it = Find-Item @(Get-CheckRc) 'RC main 需要處理'
Assert-True ($it.Level -eq 'FAIL' -and -not $it.FixId -and $it.Hint -match '/login') '受信任裝置未登記：提示 /login，不自動處理'
Write-Utf8 $mainOut "=== [start] x`nsession expired for trusted-device check`n"
$it = Find-Item @(Get-CheckRc) 'RC main 需要處理'
Assert-True ($it.Hint -match '18') '受信任裝置登入過期：提示 18 小時'
Write-Utf8 $mainOut "=== [start] old`nWorkspace not trusted`n=== [start] new`nConnected`n"
Assert-True ($null -eq (Find-Item @(Get-CheckRc) 'RC main 需要處理')) '只看最後一次啟動之後的輸出'
Remove-Item -LiteralPath $mainOut -Force
Reset-Check
$Script:FakeConns = @{}
$Script:FakeRun.started = $Script:FakeNow - 600
$it = Find-Item @(Get-CheckRc) 'RC main'
Assert-True ($it.Level -eq 'WARN' -and $it.Detail -match '沒有任何對外連線') '沒有連線（已啟動一段時間）'
$Script:FakeRun.started = $Script:FakeNow - 30
Assert-Eq (Find-Item @(Get-CheckRc) 'RC main').Level 'INFO' '剛啟動還在連線'
Reset-Check
(Get-SubDict $Script:State.rc 'main').off = $true
Assert-Eq (Find-Item @(Get-CheckRc) 'RC main').Level 'SKIP' '依指令停止'
Reset-Check
$Script:Cfg.Rc.Servers = @(@{ Name = 'main'; Enabled = $false })
Assert-Eq (Find-Item @(Get-CheckRc) 'RC main').Level 'SKIP' 'guard.json 停用該伺服器'
Reset-Check
$Script:Cfg.Rc.Enabled = $false
Assert-Eq (Find-Item @(Get-CheckRc) 'Remote Control').Level 'SKIP' 'RC 已停用'

# ── Desktop、系統、守護程式 ───────────────────────────────────────────────
Section '檢查：Desktop、系統、守護程式'
Reset-Check
$Script:FakeFacts = New-Facts -Running $true
Assert-Eq (Find-Item @(Get-CheckDesktop) '執行狀態').Level 'PASS' 'Desktop 運作中'
$Script:FakeFacts = New-Facts -Running $false
$it = Find-Item @(Get-CheckDesktop) '執行狀態'
Assert-True ($it.Level -eq 'WARN' -and $it.FixId -eq 'loop') 'Desktop 沒有在執行：交給守護迴圈'
$Script:FakeFacts = New-Facts -Running $true -Responding $false
Assert-Eq (Find-Item @(Get-CheckDesktop) '執行狀態').Level 'WARN' 'Desktop 無回應'
$Script:FakeFacts = New-Facts -Running $true -Ver '2.37000.1' -Installed '2.37337.1.0'
Assert-Eq (Find-Item @(Get-CheckDesktop) '版本').Level 'WARN' '執行中版本低於已安裝'
$Script:FakeFacts = New-Facts -Running $false
$Script:State.desktop.userOff = $true
Assert-Eq (Find-Item @(Get-CheckDesktop) '執行狀態').Level 'INFO' '依指令關閉'
$Script:State.desktop.userOff = $false
$Script:FakeFacts = New-Facts -Running $false
$Script:FakeFacts.Inst = @{ Type = 'None'; Version = ''; Root = '' }
Assert-Eq (Find-Item @(Get-CheckDesktop) 'Desktop').Level 'INFO' '沒有安裝 Desktop'
$Script:Cfg.Desktop.Enabled = $false
Assert-Eq (Find-Item @(Get-CheckDesktop) 'Desktop').Level 'SKIP' '未啟用 Desktop 守護'
Reset-Check
Assert-Eq (Find-Item @(Get-CheckSystem) '睡眠設定').Level 'PASS' '插電不睡眠'
$Script:FakeSleep = @{ AcSec = 1800; DcSec = 900 }
$it = Find-Item @(Get-CheckSystem) '睡眠設定'
Assert-True ($it.Level -eq 'WARN' -and $it.FixId -eq 'sleep') '桌機插電會睡眠：可自動修'
$Script:FakeBattery = $true
$it = Find-Item @(Get-CheckSystem) '睡眠設定'
Assert-True ($it.Level -eq 'WARN' -and -not $it.FixId) '筆電：只提醒，不替使用者改電源設定'
$Script:FakeSleep = $null
Assert-Eq (Find-Item @(Get-CheckSystem) '睡眠設定').Level 'INFO' '讀不到電源設定'
Assert-Eq (Find-Item @(Get-CheckSystem) '網路').Level 'PASS' '有網路'
$Script:FakeInternet = $false
Assert-Eq (Find-Item @(Get-CheckSystem) '網路').Level 'FAIL' '沒有網路'
Assert-Eq (Find-Item @(Get-CheckSystem) '開機自動登入').Level 'INFO' '未設定自動登入：說明重開機需要登入'
Reset-Check
$st = Join-Path $Script:P.Logs 'status.txt'
Remove-Item -LiteralPath $st -Force -ErrorAction SilentlyContinue
Assert-Eq (Find-Item @(Get-CheckGuard) '最近一次巡檢').Level 'INFO' '剛安裝：還沒有狀態檔'
Set-Content -LiteralPath $st -Value 'x'
Assert-Eq (Find-Item @(Get-CheckGuard) '最近一次巡檢').Level 'PASS' '剛巡檢過'
(Get-Item -LiteralPath $st).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-3)
$it = Find-Item @(Get-CheckGuard) '最近一次巡檢'
Assert-True ($it.Level -eq 'WARN' -and $it.FixId -eq 'tasks') '3 小時沒巡檢：檢查排程'
Remove-Item -LiteralPath $st -Force
$Script:State.guard.debugUntil = $Script:FakeNow + 600
Assert-Eq (Find-Item @(Get-CheckGuard) 'DEBUG 記錄').Level 'INFO' 'DEBUG 開著'

# ── 彙整、報告、修復計畫 ──────────────────────────────────────────────────
Section '檢查：彙整、報告、修復計畫'
Reset-Check
Set-FakeTasks
$seen = New-Object System.Collections.ArrayList
$healthy = @(Get-GuardCheckItems -OnGroup { param($fn, $its) [void]$seen.Add($fn) })
Assert-Eq $seen.Count 9 '每組都有回報進度'
Assert-Eq @($healthy | Where-Object { $_.Name -eq '檢查過程出錯' }).Count 0 '健康環境：每一組都能順利跑完'
Assert-True (@($healthy | Where-Object { $_.Group -eq 'Remote Control' }).Count -gt 0) '有 RC 項目'
$seen.Clear()
& {
    function Get-CheckGuard { throw 'boom' }
    $script:brokenItems = @(Get-GuardCheckItems -OnGroup { param($fn, $its) [void]$seen.Add($fn) })
}
$it = Find-Item $script:brokenItems '檢查過程出錯' 'Get-CheckGuard'
Assert-True ($it -and $it.Level -eq 'WARN' -and $it.Detail -match 'boom') '某組檢查出錯：記成一項，其餘照常'
Assert-Eq $seen.Count 9 '出錯的那組也有回報進度'
Assert-Eq @($script:brokenItems | Where-Object { $_.Group -eq 'Remote Control' }).Count @($healthy | Where-Object { $_.Group -eq 'Remote Control' }).Count '其他組不受影響'
$mix = @(
    (New-CheckItem 'G1' 'a' 'PASS' 'ok'), (New-CheckItem 'G1' 'b' 'WARN' 'w' 'hint-w' 'tasks'), (New-CheckItem 'G2' 'c' 'FAIL' 'f' 'hint-f' 'rcstart' 'main'),
    (New-CheckItem 'G2' 'd' 'SKIP' 's'), (New-CheckItem 'G2' 'e' 'INFO' 'i' 'hint-i'),
    (New-CheckItem 'G2' 'f' 'FAIL' 'f2' 'hint-f2' 'firstrun' 'main'), (New-CheckItem 'G2' 'g' 'FAIL' 'f3' 'h' 'firstrun' 'work'),
    (New-CheckItem 'G2' 'h' 'FAIL' 'f4' 'h' 'bypass'), (New-CheckItem 'G2' 'i' 'WARN' 'w' 'h' 'helper'), (New-CheckItem 'G2' 'j' 'WARN' 'w' 'h' 'loop')
)
$c = Get-CheckCounts $mix
Assert-True ($c.PASS -eq 1 -and $c.WARN -eq 3 -and $c.FAIL -eq 4 -and $c.SKIP -eq 1 -and $c.INFO -eq 1) '統計'
$txt = Format-CheckText -Items $mix
Assert-True ($txt -match 'hint-w' -and $txt -match 'hint-f' -and $txt -notmatch 'hint-i') 'WARN／FAIL 才附建議'
Assert-True ($txt -match '\[G1\]' -and $txt -match '\[G2\]') '分組'
Assert-True ($txt -match "`r`n") '報告用 CRLF 換行（記事本可讀）'
$plan = @(Get-FixPlan @($mix | Where-Object { $_.Level -eq 'FAIL' -or $_.Level -eq 'WARN' }))
Assert-Eq (($plan | ForEach-Object { $_.FixId }) -join ',') 'helper,bypass,tasks,firstrun,rcstart' '修復順序：先 helper／設定，再排程，最後啟動'
Assert-Eq ((@($plan | Where-Object { $_.FixId -eq 'firstrun' })[0].Targets | Sort-Object) -join ',') 'main,work' '首次設定涵蓋兩台'
Assert-True (-not ($plan | Where-Object { $_.FixId -eq 'loop' })) 'loop 類不在修復計畫裡（交給守護迴圈）'
Assert-Eq @(Get-RcSessionUrls).Count 0 '沒有 UP 的伺服器：沒有網址'
$s = Get-SubDict $Script:State.rc 'main'
$s.sessionId = 'session_01ABCDEFGHIJKLMN'
$s.status = 'DOWN'
Assert-Eq @(Get-RcSessionUrls).Count 0 '不是 UP 就不列網址'
$s.status = 'UP'
$urls = @(Get-RcSessionUrls)
Assert-Eq $urls[0] 'main：https://claude.ai/code/session_01ABCDEFGHIJKLMN' 'UP 的伺服器列出網址'
$ln = Get-LoopProgressLine
Assert-True ($ln -match 'Desktop：' -and $ln -match 'RC main：UP') '進度列'

# ── Set-GuardConfigValue、Invoke-WithStateLock ─────────────────────────────
Section 'Set-GuardConfigValue 與狀態鎖'
Reset-Check
Remove-Item -LiteralPath $Script:P.Config -Force -ErrorAction SilentlyContinue
Assert-True (Set-GuardConfigValue -KeyPath @('Rc', 'BypassAccepted') -Value $true) '建立 guard.json'
Assert-True ((Read-JsonFile $Script:P.Config).Rc.BypassAccepted -eq $true) '寫入檔案'
Assert-True ($Script:Cfg.Rc.BypassAccepted -eq $true) '記憶體中的設定同步更新'
Assert-True (Set-GuardConfigValue -KeyPath @('Install', 'PrevAcSleepSec') -Value 1800) '新增巢狀區段'
$g = Read-JsonFile $Script:P.Config
Assert-True ($g.Rc.BypassAccepted -eq $true -and $g.Install.PrevAcSleepSec -eq 1800) '原有的設定保留'
Write-Utf8 $Script:P.Config '{ "Rc": { "X": 1 }, // 註解'
$badBefore = [IO.File]::ReadAllText($Script:P.Config)
Assert-True (-not (Set-GuardConfigValue -KeyPath @('Rc', 'Y') -Value 2)) '無法解析的 guard.json：不覆寫'
Assert-Eq ([IO.File]::ReadAllText($Script:P.Config)) $badBefore '原檔不動'
Remove-Item -LiteralPath $Script:P.Config -Force
Reset-Check
$Script:Ran = 0
Assert-True (Invoke-WithStateLock -Action { $Script:Ran++; $Script:State.guard.paused = $true } -WaitSec 1) '拿到鎖：執行'
Assert-True ($Script:Ran -eq 1 -and (Read-JsonFile $Script:P.State).guard.paused -eq $true) '拿到鎖：修改已存檔'
$Script:Acquire = $false
$Script:State.guard.paused = $false
Assert-True (-not (Invoke-WithStateLock -Action { $Script:Ran++ } -WaitSec 1)) '拿不到鎖：不執行也不存檔'
Assert-Eq $Script:Ran 1 '拿不到鎖：動作沒有執行'
Assert-True ((Read-JsonFile $Script:P.State).guard.paused -eq $true) '拿不到鎖：磁碟上的狀態沒被舊資料蓋掉'
Remove-Item -LiteralPath $Script:P.State -Force -ErrorAction SilentlyContinue

# ── 自動修復的動作 ──────────────────────────────────────────────────────
Section '自動修復的動作'
& {
Reset-Check
$Script:Calls = New-Object System.Collections.ArrayList
$Script:FakeRegFail = 0
$Script:FakeInstalledCli = 'C:\fake\claude.exe'
$Script:ExeArgs = $null
$Script:SleepCalls = 0
function Register-GuardTasks { [void]$Script:Calls.Add('register'); return $Script:FakeRegFail }
function Build-HiddenRun { param($HomeDir) [void]$Script:Calls.Add('build'); return @{ ok = $true; msg = 'x' } }
function Install-ClaudeCli { [void]$Script:Calls.Add('installcli'); return $Script:FakeInstalledCli }
function Start-RcServer { param($Name) [void]$Script:Calls.Add("start:$Name"); return "RC $Name 已啟動" }
function Invoke-Exe { param($File, $Arguments, $TimeoutSec, $WorkDir, [switch]$CleanEnv, $Env) $Script:ExeArgs = @($Arguments); return @{ Code = 0; Out = ''; Err = ''; TimedOut = $false } }
$r = Invoke-CheckFix -FixId 'tasks'
Assert-True ($r.ok -and $Script:Calls -contains 'register') '重新註冊排程'
$Script:FakeRegFail = 2
$r = Invoke-CheckFix -FixId 'tasks'
Assert-True (-not $r.ok -and $r.msg -match '2') '註冊失敗：回報'
$r = Invoke-CheckFix -FixId 'helper'
Assert-True ($r.ok -and $Script:Calls -contains 'build') '重新編譯 helper'
$r = Invoke-CheckFix -FixId 'cli'
Assert-True $r.ok '安裝 CLI'
$Script:FakeInstalledCli = ''
$r = Invoke-CheckFix -FixId 'cli'
Assert-True (-not $r.ok) '安裝 CLI 失敗'
$Script:Calls.Clear()
$r = Invoke-CheckFix -FixId 'rcstart' -Targets @('main', 'work')
Assert-True ($r.ok -and ($Script:Calls -join ',') -eq 'start:main,start:work') '啟動每一台 RC'
$r = Invoke-CheckFix -FixId 'nonsense'
Assert-True (-not $r.ok -and $r.msg -match 'nonsense') '不認得的類型'
$r = Invoke-CheckFix -FixId 'login'
Assert-True (-not $r.ok -and $r.msg -match '視窗') '登入需要在視窗中進行'
$r = Invoke-CheckFix -FixId 'firstrun' -Targets @('main')
Assert-True (-not $r.ok -and $r.msg -match '視窗') '首次設定需要在視窗中進行'
$Script:State.guard.paused = $true
$r = Invoke-CheckFix -FixId 'resume'
Assert-True ($r.ok -and -not $Script:State.guard.paused) '恢復守護'
# 免核准：沒有本人同意時，不動 settings.json
$spath = Get-ClaudeSettingsPath
$orig = "{`n  `"model`": `"opus`"`n}`n"
Write-Utf8 $spath $orig
$Script:Cfg.Rc.BypassAccepted = $false
$r = Invoke-CheckFix -FixId 'bypass'
Assert-True (-not $r.ok) '沒有事先同意：不修改'
Assert-Eq ([IO.File]::ReadAllText($spath)) $orig 'settings.json 原封不動'
$Script:Cfg.Rc.BypassAccepted = $true
$r = Invoke-CheckFix -FixId 'bypass'
Assert-True ($r.ok -and (Get-ClaudeSettingBool -Key $Script:ClaudeBypassKey) -eq 'true') '已同意：設定完成'
Assert-Eq ([IO.File]::ReadAllText($spath)) "{`n  `"$($Script:ClaudeBypassKey)`": true,`n  `"model`": `"opus`"`n}`n" 'settings.json 只多了一行'
Assert-True ((Read-JsonFile $Script:P.Config).Install.BypassAddedByGuard -eq $true) '記錄是 ClaudeGuard 加的（解除安裝時可還原）'
$r = Invoke-CheckFix -FixId 'bypass'
Assert-True ($r.ok -and $r.msg -match '本來就已設定') '再次執行：不重複修改'
Remove-Item -LiteralPath $spath -Force
Remove-Item -LiteralPath $Script:P.Config -Force
# 壞掉的 settings.json：不動
Write-Utf8 $spath '{"model": '
$r = Invoke-CheckFix -FixId 'bypass'
Assert-True (-not $r.ok) 'settings.json 壞掉：不修改'
Assert-Eq ([IO.File]::ReadAllText($spath)) '{"model": ' '壞掉的 settings.json 原封不動'
Remove-Item -LiteralPath $spath -Force
Remove-Item -LiteralPath $Script:P.Config -Force -ErrorAction SilentlyContinue
# 桌機睡眠
function Get-SleepTimeouts { $Script:SleepCalls++; if ($Script:SleepCalls -le 1) { return @{ AcSec = 1800; DcSec = 900 } } return @{ AcSec = 0; DcSec = 900 } }
$r = Invoke-CheckFix -FixId 'sleep'
Assert-True ($r.ok -and ($Script:ExeArgs -join ' ') -eq '/change standby-timeout-ac 0') '插電不睡眠：只改 standby-timeout-ac'
Assert-True ((Read-JsonFile $Script:P.Config).Install.PrevAcSleepSec -eq 1800) '記下原本的值（解除安裝時還原）'
Remove-Item -LiteralPath $Script:P.Config -Force -ErrorAction SilentlyContinue
}

# ── Test-NeedProbe ──────────────────────────────────────────────────────
Section 'Test-NeedProbe'
Reset-Check
$Script:Cfg.Rc.E2E.Enabled = $true
Assert-True (Test-NeedProbe) '從沒測過 → 需要'
(Get-SubDict $Script:State.rc 'main').e2e = @{ at = $Script:FakeNow - 100; ok = $true; why = 'ok' }
Assert-True (-not (Test-NeedProbe)) '剛通過 → 不需要'
(Get-SubDict $Script:State.rc 'main').e2e = @{ at = $Script:FakeNow - 4000; ok = $true; why = 'ok' }
Assert-True (Test-NeedProbe) '通過超過 30 分鐘 → 再測'
(Get-SubDict $Script:State.rc 'main').e2e = @{ at = $Script:FakeNow - 100; ok = $false; why = 'x' }
Assert-True (Test-NeedProbe) '失敗過 → 再測'
(Get-SubDict $Script:State.rc 'main').e2e = @{ at = $Script:FakeNow - 100; ok = $null; why = '不支援' }
Assert-True (-not (Test-NeedProbe)) '不支援 → 不重複測'
$Script:Cfg.Rc.E2E.Enabled = $false
Assert-True (-not (Test-NeedProbe)) '端對端停用'

# ── Invoke-GuardCheck：唯讀檢查 ─────────────────────────────────────────
Section 'Invoke-GuardCheck：唯讀檢查'
& {
Reset-Check
$Script:Cfg.SyncDir = Join-Path $tmp 'sync2'
$Script:P.SyncHost = Join-Path $Script:Cfg.SyncDir 'TESTPC'
New-Item -ItemType Directory -Path $Script:P.SyncHost -Force | Out-Null
$Script:GroupItems = @(
    (New-CheckItem 'G' 'good' 'PASS' 'ok'),
    (New-CheckItem 'G' 'url' 'INFO' 'https://claude.ai/code/session_01ABCDEFGHIJKLMN'),
    (New-CheckItem 'G' 'mail' 'INFO' 'owner bob@example.com')
)
function Get-GuardCheckItems { param([scriptblock]$OnGroup) return $Script:GroupItems }
Remove-Item -LiteralPath $Script:P.State, (Join-Path $Script:P.Logs 'status.txt') -Force -ErrorAction SilentlyContinue
$r = Invoke-GuardCheck
Assert-Eq $r.Exit 0 '全部正常：結束碼 0'
Assert-True (Test-Path -LiteralPath (Join-Path $Script:P.Logs 'check.txt')) '寫出 logs\check.txt'
Assert-True ((Read-JsonFile (Join-Path $Script:P.Logs 'check.json')).counts.PASS -eq 1) '寫出 check.json'
Assert-True (-not (Test-Path -LiteralPath $Script:P.State)) '唯讀檢查不寫 state.json'
Assert-True (-not (Test-Path -LiteralPath (Join-Path $Script:P.Logs 'status.txt'))) '唯讀檢查不寫 status.txt'
$syncTxt = [IO.File]::ReadAllText((Join-Path $Script:P.SyncHost 'check.txt'))
Assert-True ($syncTxt -notmatch 'bob@example.com' -and $syncTxt -match 'ABCDEFGHIJKLMN') '同步資料夾的報告：遮蔽 email、保留會話網址'
Assert-True ([IO.File]::ReadAllText((Join-Path $Script:P.Logs 'check.txt')) -match 'bob@example.com') '本機報告是完整的'
$bytes = [IO.File]::ReadAllBytes((Join-Path $Script:P.Logs 'check.txt'))
Assert-True ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) '報告是 UTF-8 BOM（記事本可讀中文）'
$Script:GroupItems += (New-CheckItem 'G' 'bad' 'FAIL' 'x' 'fix it')
$r = Invoke-GuardCheck
Assert-Eq $r.Exit 1 '有失敗項目：結束碼 1'
Assert-Eq $r.Counts.FAIL 1 '統計失敗數'
1..12 | ForEach-Object { Set-Content -LiteralPath (Join-Path $Script:P.Logs ("check-20200101-0000{0:D2}.txt" -f $_)) -Value 'old' }
$r = Invoke-GuardCheck
Assert-True (@(Get-ChildItem -LiteralPath $Script:P.Logs -Filter 'check-*.txt').Count -le 10) '歷史報告最多保留 10 份'
Assert-True (Test-Path -LiteralPath (Join-Path $Script:P.Logs 'check.txt')) '最新報告不會被清掉'
Remove-Item -LiteralPath $Script:Cfg.SyncDir -Recurse -Force
}

# ── Invoke-GuardCheck -Fix：流程 ─────────────────────────────────────────
Section 'Invoke-GuardCheck -Fix：流程'
& {
Reset-Check
$Script:Seq = 0
$Script:LoopCalls = New-Object System.Collections.ArrayList
$Script:FixCalls = New-Object System.Collections.ArrayList
$Script:Released = 0
$Script:NeedProbe = $false
$Script:SaveCount = 0
$Script:StatusCount = 0
$Script:KeepBad = $false
$Script:Observed = 0
$Script:Bad = @(
    (New-CheckItem 'G' 'tasks' 'FAIL' 'x' 'h' 'tasks'),
    (New-CheckItem 'G' 'rc' 'FAIL' 'x' 'h' 'rcstart' 'main'),
    (New-CheckItem 'G' 'ok' 'PASS' 'ok')
)
$Script:Good = @((New-CheckItem 'G' 'ok' 'PASS' 'ok'))
function Get-GuardCheckItems { param([scriptblock]$OnGroup) $Script:Seq++; if ($Script:Seq -le 1 -or $Script:KeepBad) { return $Script:Bad } return $Script:Good }
function Exit-GuardMutex { param($M) $Script:Released++ }
function Invoke-CheckFix { param([string]$FixId, [string[]]$Targets = @()) [void]$Script:FixCalls.Add("$FixId[$($Targets -join '+')]"); return @{ ok = $true; msg = 'fake ok' } }
function Invoke-GuardLoop { param([string]$Reason) [void]$Script:LoopCalls.Add("$Reason|max=$($Script:Cfg.LoopMaxMin)|incident=$Script:Incident|probe=$Script:ForceProbe"); if ($Script:LoopHook) { & $Script:LoopHook } }
function Save-State { $Script:SaveCount++ }
function Write-Status { $Script:StatusCount++ }
function Test-NeedProbe { return $Script:NeedProbe }
function Wait-GuardObserve { param([int]$Minutes) $Script:Observed++ }
$Script:Cfg.LoopMaxMin = 110
$r = Invoke-GuardCheck -Fix -WaitMin 7
Assert-Eq ($Script:FixCalls -join ' ') 'tasks[] rcstart[main]' '依順序修復'
Assert-Eq $Script:LoopCalls.Count 1 '修完讓守護迴圈跑一次'
Assert-True ($Script:LoopCalls[0] -match '^Check\|max=7\|incident=True') '迴圈以 Check 原因、WaitMin 為上限、視為事件處理'
Assert-Eq $Script:Cfg.LoopMaxMin 110 '迴圈上限還原'
Assert-Eq $r.Exit 0 '修好了：結束碼 0'
Assert-Eq $Script:Released 1 '鎖已釋放'
Assert-True ($Script:SaveCount -ge 1 -and $Script:StatusCount -ge 1) '結束前存檔並更新狀態檔'
Assert-True ($null -eq $Script:LoopHook) '進度顯示掛鉤已清除'
Assert-Eq @($r.Fixes).Count 2 '回報做了哪些修復'
# 修了還是壞：不重複做同樣的事
$Script:Seq = 0; $Script:KeepBad = $true; $Script:FixCalls.Clear(); $Script:LoopCalls.Clear(); $Script:Released = 0
$r = Invoke-GuardCheck -Fix -WaitMin 3
Assert-Eq ($Script:FixCalls -join ' ') 'tasks[] rcstart[main]' '同一項修復只做一次'
Assert-True ($Script:LoopCalls.Count -le 2) '沒有進展時不空轉'
Assert-Eq $r.Exit 1 '仍有失敗：結束碼 1'
Assert-Eq $Script:Released 1 '鎖已釋放（失敗時也一樣）'
# 全部正常
$Script:Seq = 0; $Script:KeepBad = $false; $Script:Bad = $Script:Good; $Script:FixCalls.Clear(); $Script:LoopCalls.Clear()
$r = Invoke-GuardCheck -Fix
Assert-True ($Script:FixCalls.Count -eq 0 -and $Script:LoopCalls.Count -eq 0 -and $r.Exit -eq 0) '全部正常：什麼都不做'
# 需要端對端測試
$Script:Seq = 0; $Script:NeedProbe = $true; $Script:ForceProbe = $false
$r = Invoke-GuardCheck -Fix
Assert-True ($Script:LoopCalls.Count -ge 1 -and $Script:LoopCalls[0] -match 'probe=True') '需要時讓迴圈做端對端測試'
$Script:NeedProbe = $false
# 守護迴圈丟出例外：不中斷，仍會存檔、放鎖、產生報告
$Script:Seq = 0; $Script:Bad = @((New-CheckItem 'G' 'tasks' 'FAIL' 'x' 'h' 'tasks')); $Script:Released = 0; $Script:FixCalls.Clear(); $Script:LoopCalls.Clear()
function Invoke-GuardLoop { param([string]$Reason) throw 'loop exploded' }
$r = Invoke-GuardCheck -Fix
Assert-True ($Script:Released -eq 1 -and $r.Path -and (Test-Path -LiteralPath $r.Path)) '迴圈例外：鎖已釋放、報告照樣產生'
# 拿不到鎖：只觀察
$Script:Seq = 0; $Script:Acquire = $false; $Script:FixCalls.Clear(); $Script:LoopCalls.Clear()
$Script:Bad = @((New-CheckItem 'G' 'tasks' 'FAIL' 'x' 'h' 'tasks'))
$r = Invoke-GuardCheck -Fix
Assert-True ($Script:Observed -eq 1 -and $Script:FixCalls.Count -eq 0 -and $Script:LoopCalls.Count -eq 0) '另一個守護程序佔用時：只觀察，不修改'
}

# ── 指令與狀態檔（v0.3）──────────────────────────────────────────────────
Section '指令與狀態檔（v0.3）'
& {
Reset-Check
function Invoke-GuardCheck { param([switch]$Fix, [int]$WaitMin = 10) return @{ Counts = @{ PASS = 7; WARN = 1; FAIL = 2 }; Exit = 1 } }
Invoke-GuardCommand @{ Cmd = 'check'; Arg = '' }
Assert-True ($Script:State.lastCommand.result -match '通過 7' -and $Script:State.lastCommand.result -match '失敗 2') 'check 指令回報統計'
Invoke-GuardCommand @{ Cmd = 'debug-on'; Arg = '' }
Assert-True (Test-DebugActive) 'debug-on'
Assert-True ((Get-StatusText) -match 'DEBUG 記錄：開啟中') '狀態檔顯示 DEBUG 開著'
Invoke-GuardCommand @{ Cmd = 'debug-off'; Arg = '' }
Assert-True (-not (Test-DebugActive)) 'debug-off'
Write-JsonFile -Path (Join-Path $Script:P.Logs 'check.json') -Obj @{ at = $Script:FakeNow - 120; counts = @{ PASS = 5; WARN = 1; FAIL = 0 } }
Assert-True ((Get-StatusText) -match '最近檢查：.*通過 5／注意 1／失敗 0') '狀態檔顯示最近檢查'
Assert-True ((Get-StatusText) -match 'check / debug / debug-on / debug-off') '指令說明列出新指令'
Remove-Item -LiteralPath (Join-Path $Script:P.Logs 'check.json') -Force
$Script:State.guard.debugUntil = 0
Write-GuardDebug 'should-not-be-logged'
Assert-True (-not ((Test-Path -LiteralPath $Script:LogFile) -and ([IO.File]::ReadAllText($Script:LogFile) -match 'should-not-be-logged'))) 'DEBUG 關閉時不寫額外記錄'
[void](Set-DebugMode -On $true -Minutes 5)
Write-GuardDebug 'trace-line-1'
Assert-True ([IO.File]::ReadAllText($Script:LogFile) -match '\[DEBUG\].*trace-line-1') 'DEBUG 開啟時寫入'
Assert-True ([int64]$Script:State.guard.debugUntil -le $Script:FakeNow + 301) '到期時間'
[void](Set-DebugMode -On $false)
Assert-True (-not (Test-DebugActive)) '關閉後不再記錄'
# Enable-DebugSafely：拿得到鎖就直接開；拿不到就把 debug-on 丟進 inbox
$Script:State.guard.debugUntil = 0
Assert-Eq (Enable-DebugSafely) 'on' '拿到鎖：直接開啟'
Assert-True ((Read-JsonFile $Script:P.State).guard.debugUntil -gt $Script:FakeNow) '開啟狀態已存檔'
Assert-Eq (Enable-DebugSafely) 'already' '已經開著'
$Script:Acquire = $false
$Script:State.guard.debugUntil = 0
$Script:Cfg.Remote.Token = 'tok123'
Assert-Eq (Enable-DebugSafely) 'queued' '拿不到鎖：排進 inbox'
Assert-True (Test-Path -LiteralPath (Join-Path $Script:P.Inbox 'debug-on@tok123')) 'inbox 檔名帶 token'
Remove-Item -LiteralPath (Join-Path $Script:P.Inbox 'debug-on@tok123') -Force
Remove-Item -LiteralPath $Script:P.State -Force -ErrorAction SilentlyContinue
}

# ── 除錯包 ──────────────────────────────────────────────────────────────
Section '除錯包'
& {
Reset-Check
Write-Utf8 $Script:P.State '{"guard": {"note": "owner bob@example.com"}}'
Write-Utf8 $Script:LogFile "2026-10-15 [INFO] user C:\Users\alice\x token=abc123secret`r`n"
Write-Utf8 (Join-Path $Script:P.RcDir 'main.out.log') "=== [start]`nView: https://claude.ai/code/session_01ABCDEFGHIJKLMN`n"
Write-Utf8 (Join-Path $Script:P.Logs 'install-20261015-000000.txt') 'install transcript bob@example.com'
$env:USERNAME = 'alice'
function Get-GuardCheckItems { param([scriptblock]$OnGroup) return @((New-CheckItem 'G' 'x' 'PASS' 'ok')) }
function Get-DiagText { param([switch]$WithDoctor) return 'diag mail: bob@example.com' }
function Get-DebugEnvText { return 'env' }
function Get-DebugNetText { return 'net' }
function Get-DebugEventText { return 'events' }
function Get-ScheduledTask { param($TaskName, $ErrorAction) return @([pscustomobject]@{ TaskName = 'ClaudeGuard-Patrol' }, [pscustomobject]@{ TaskName = 'ClaudeGuard-Gate' }) }
function Export-ScheduledTask { param($TaskName, $ErrorAction) return "<Task name=`"$TaskName`"/>" }
function Read-Entry {
    param($Zip, [string]$Name)
    $e = $Zip.GetEntry($Name)
    $sr = New-Object IO.StreamReader($e.Open(), (New-Object System.Text.UTF8Encoding($false)), $false)
    try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
1..6 | ForEach-Object { Set-Content -LiteralPath (Join-Path $Script:P.Logs ("debug-20200101-00000{0}.zip" -f $_)) -Value 'old' }
$zipPath = Invoke-DebugBundle
Assert-True (Test-Path -LiteralPath $zipPath) '產生 zip'
Assert-True ((Split-Path -Leaf $zipPath) -match '^debug-\d{8}-\d{6}\.zip$') '檔名格式'
Assert-True (-not (Test-Path -LiteralPath ($zipPath + '.tmp'))) '暫存檔已清掉'
Assert-True (@(Get-ChildItem -LiteralPath $Script:P.Logs -Filter 'debug-*.zip').Count -le 5) '最多保留 5 份'
$za = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    $names = @($za.Entries | ForEach-Object { $_.FullName })
    foreach ($want in @('README.txt', 'check.txt', 'status.txt', 'diag.txt', 'environment.txt', 'network.txt', 'eventlog.txt', 'processes.txt', 'claude-files.txt', 'files.txt',
            'state.json.txt', 'guard.log.txt', 'rc-main.out.log.txt', 'task-ClaudeGuard-Patrol.xml.txt', 'task-ClaudeGuard-Gate.xml.txt', 'install-20261015-000000.txt')) {
        Assert-True ($names -contains $want) "包含 $want"
    }
    Assert-True (@($names | Where-Object { $_ -match '[\\/]' }).Count -eq 0) '項目名稱沒有路徑分隔符號'
    $st3 = $za.GetEntry('diag.txt').Open()
    $b = New-Object byte[] 3
    [void]$st3.Read($b, 0, 3)
    $st3.Dispose()
    Assert-True ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) '文字項目是 UTF-8 BOM（Windows 記事本可正確顯示中文）'
    $all = ($names | ForEach-Object { Read-Entry $za $_ }) -join "`n"
    Assert-True ($all -notmatch 'bob@example\.com') '所有項目都沒有 email'
    Assert-True ($all -notmatch 'alice') '所有項目都沒有使用者名稱'
    Assert-True ($all -notmatch 'abc123secret') '所有項目都沒有 token 內容'
    Assert-True ($all -notmatch 'ABCDEFGHIJKLMN') '所有項目都沒有會話 ID'
    Assert-True ((Read-Entry $za 'rc-main.out.log.txt') -match 'claude\.ai/code/session_') '但保留網址的形式（方便判斷是否取得會話）'
    Assert-True ((Read-Entry $za 'README.txt') -match '不包含') 'README 說明不含什麼'
    Assert-True ((Read-Entry $za 'README.txt') -match 'rc-main\.out\.log\.txt') 'README 列出收集的項目'
    Assert-True ((Read-Entry $za 'task-ClaudeGuard-Patrol.xml.txt') -match 'ClaudeGuard-Patrol') '排程 XML'
}
finally { $za.Dispose() }
# 某個項目收集失敗時，其他項目照常
function Get-DebugEventText { throw 'event log unavailable' }
$zip2 = Invoke-DebugBundle
$za = [System.IO.Compression.ZipFile]::OpenRead($zip2)
try {
    $names2 = @($za.Entries | ForEach-Object { $_.FullName })
    Assert-True ($names2 -contains 'eventlog.txt' -and $names2 -contains 'processes.txt' -and $names2 -contains 'README.txt') '單項失敗不影響整包'
    Assert-True ((Read-Entry $za 'eventlog.txt') -match '收集失敗') '失敗的項目寫明原因'
}
finally { $za.Dispose() }
Remove-Item Env:\USERNAME -ErrorAction SilentlyContinue
}

Section '除錯包：Claude 檔案只列鍵名'
Reset-Check
$cj = Join-Path $env:USERPROFILE '.claude.json'
Write-Utf8 $cj '{"oauthAccount": {"emailAddress": "bob@example.com"}, "projects": {}, "userID": "abc-secret"}'
$txt = Get-DebugClaudeFilesText
Assert-True ($txt -match 'oauthAccount' -and $txt -match 'projects') '列出頂層鍵名'
Assert-True ($txt -notmatch 'bob@example.com' -and $txt -notmatch 'abc-secret') '不含任何值'
Remove-Item -LiteralPath $cj -Force
Assert-True ((Get-DebugFilesText) -match '== ') '檔案清單'
Reset-Env
}

# ── install.ps1（v0.3 一鍵安裝）──────────────────────────────────────────
Section 'install.ps1：決策、設定、檔案、捷徑'
& {
. (Join-Path $root 'install.ps1') -LibOnly

# 每個案例用全新的使用者資料夾；結束後還原環境變數
$envNames = @('LOCALAPPDATA', 'APPDATA', 'USERPROFILE', 'OneDrive', 'OneDriveConsumer', 'OneDriveCommercial')
$envBackup = @{}
foreach ($n in $envNames) { $envBackup[$n] = [Environment]::GetEnvironmentVariable($n) }
$Script:InstN = 0
function New-InstEnv {
    $Script:InstN++
    $b = Join-Path $tmp ('inst' + $Script:InstN)
    foreach ($kv in @(@('LOCALAPPDATA', 'local'), @('USERPROFILE', 'home'), @('APPDATA', 'roaming'))) {
        $p = Join-Path $b $kv[1]
        New-Item -ItemType Directory -Path $p -Force | Out-Null
        [Environment]::SetEnvironmentVariable($kv[0], $p)
    }
    foreach ($v in @('OneDrive', 'OneDriveConsumer', 'OneDriveCommercial')) { [Environment]::SetEnvironmentVariable($v, $null) }
    return $b
}
function New-Opt {
    param([hashtable]$Over = @{})
    $o = @{
        Yes = $false; AcceptBypass = $false; NoDesktop = $false; NoRc = $false; NoElevated = $false; SkipCheck = $false; DisableSleepOnAC = $false
        SyncDir = ''; ProjectsRoot = ''; MainDir = ''; PermissionMode = ''; PermissionModeGiven = $false
    }
    foreach ($k in $Over.Keys) { $o[$k] = $Over[$k] }
    return $o
}
function Put-Text {
    param([string]$Path, [string]$Text)
    $d = Split-Path -Parent $Path
    if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
$perm0 = @{ Mode = 'default'; Ask = $false; Consent = $false }
$noOpt = New-Opt

# ── 權限模式 ──
$p = Get-PermissionPlan -Existing @{} -O $noOpt -SettingState 'absent'
Assert-True ($p.Mode -eq 'default' -and $p.Ask -eq $true -and $p.Consent -eq $false) '全新安裝：預設 default 並詢問'
$p = Get-PermissionPlan -Existing @{} -O (New-Opt @{ AcceptBypass = $true }) -SettingState 'absent'
Assert-True ($p.Mode -eq 'bypassPermissions' -and $p.Consent -and -not $p.Ask) '-AcceptBypass：免核准、已同意、不再問'
$p = Get-PermissionPlan -Existing @{ Rc = @{ DefaultPermissionMode = 'bypassPermissions'; BypassAccepted = $true } } -O $noOpt -SettingState 'absent'
Assert-True ($p.Mode -eq 'bypassPermissions' -and $p.Consent -and -not $p.Ask) '先前已同意：沿用，不再問'
$p = Get-PermissionPlan -Existing @{ Rc = @{ DefaultPermissionMode = 'bypassPermissions' } } -O $noOpt -SettingState 'true'
Assert-True ($p.Consent -and -not $p.Ask) 'settings.json 本來就是 true：視為已同意'
$p = Get-PermissionPlan -Existing @{ Rc = @{ DefaultPermissionMode = 'bypassPermissions' } } -O $noOpt -SettingState 'absent'
Assert-True ($p.Mode -eq 'bypassPermissions' -and $p.Ask -and -not $p.Consent) '舊設定是免核准但沒有同意紀錄：要問'
$p = Get-PermissionPlan -Existing @{ Rc = @{ DefaultPermissionMode = 'plan' } } -O $noOpt -SettingState 'absent'
Assert-True ($p.Mode -eq 'plan' -and -not $p.Ask) '自訂模式（plan）：保留，不問'
$p = Get-PermissionPlan -Existing @{ Rc = @{ DefaultPermissionMode = 'default' } } -O $noOpt -SettingState 'absent'
Assert-True ($p.Mode -eq 'default' -and $p.Ask) '既有 default：再給一次改成免核准的機會'
$p = Get-PermissionPlan -Existing @{} -O (New-Opt @{ PermissionModeGiven = $true; PermissionMode = 'default' }) -SettingState 'absent'
Assert-True ($p.Mode -eq 'default' -and -not $p.Ask) '明確指定 default：不問'
$p = Get-PermissionPlan -Existing @{} -O (New-Opt @{ PermissionModeGiven = $true; PermissionMode = 'auto' }) -SettingState 'absent'
Assert-True ($p.Mode -eq 'auto' -and -not $p.Ask) '明確指定 auto：不問'
$p = Get-PermissionPlan -Existing @{} -O (New-Opt @{ PermissionModeGiven = $true; PermissionMode = 'bypassPermissions' }) -SettingState 'absent'
Assert-True ($p.Mode -eq 'bypassPermissions' -and $p.Ask -and -not $p.Consent) '指定免核准但沒有同意：要問'
$p = Get-PermissionPlan -Existing @{} -O (New-Opt @{ PermissionModeGiven = $true; PermissionMode = 'bypassPermissions'; AcceptBypass = $true }) -SettingState 'absent'
Assert-True ($p.Consent -and -not $p.Ask) '指定免核准並同意：不問'

# ── 設定組合 ──
$b1 = New-InstEnv
$r = New-InstallConfig -Existing @{} -O $noOpt -Perm $perm0
$c = $r.Config
Assert-True ($c.SyncDir -eq '' -and $r.SyncSource -eq 'none') '找不到雲端資料夾：SyncDir 空白'
Assert-Eq $c.Rc.ProjectsRoot (Join-Path $env:USERPROFILE 'ClaudeProjects') '預設專案根目錄'
Assert-True (@($c.Rc.Servers).Count -eq 1 -and $c.Rc.Servers[0].Name -eq 'main') '預設一台 main'
Assert-Eq $c.Rc.DefaultPermissionMode 'default' '權限模式寫入'
Assert-True (-not $c.Rc.Contains('BypassAccepted')) '沒同意就不寫 BypassAccepted'
Assert-True (($c.Desktop -is [hashtable]) -and ($c.Install -is [hashtable])) '子區塊都存在'
$od = Join-Path $b1 'OneDrive'
New-Item -ItemType Directory -Path $od -Force | Out-Null
[Environment]::SetEnvironmentVariable('OneDrive', $od)
$r = New-InstallConfig -Existing @{} -O $noOpt -Perm $perm0
Assert-True ($r.Config.SyncDir -eq (Join-Path $od 'ClaudeGuard') -and $r.SyncSource -eq 'guess') '自動找到 OneDrive'
$r = New-InstallConfig -Existing @{ SyncDir = '' } -O $noOpt -Perm $perm0
Assert-True ($r.Config.SyncDir -eq '' -and $r.SyncSource -eq 'existing') '既有的空白設定（明確不用）不被覆蓋'
$r = New-InstallConfig -Existing @{ SyncDir = 'D:\x' } -O $noOpt -Perm $perm0
Assert-Eq $r.Config.SyncDir 'D:\x' '沿用既有的 SyncDir'
$r = New-InstallConfig -Existing @{ SyncDir = 'D:\x' } -O (New-Opt @{ SyncDir = 'E:\y' }) -Perm $perm0
Assert-Eq $r.Config.SyncDir 'E:\y' '參數優先'
[Environment]::SetEnvironmentVariable('OneDrive', $null)
$db = Join-Path $env:USERPROFILE 'Dropbox'
New-Item -ItemType Directory -Path $db -Force | Out-Null
$r = New-InstallConfig -Existing @{} -O $noOpt -Perm $perm0
Assert-Eq $r.Config.SyncDir (Join-Path $db 'ClaudeGuard') '沒有 OneDrive 時找 Dropbox'
Remove-Item -LiteralPath $db -Recurse -Force
$r = New-InstallConfig -Existing @{} -O (New-Opt @{ ProjectsRoot = $env:USERPROFILE }) -Perm $perm0
Assert-True ($r.Config.Rc.ProjectsRoot -eq (Join-Path $env:USERPROFILE 'ClaudeProjects') -and @($r.Notes).Count -ge 1) '專案根目錄是主目錄：改用子資料夾並說明'
$pr = Join-Path $env:USERPROFILE 'p'
$ex = @{ Rc = @{ ProjectsRoot = $pr; Servers = @(@{ Name = 'main'; Dir = $env:USERPROFILE }, @{ Name = 'work'; Dir = $env:USERPROFILE }, 'junk', 5) } }
$r = New-InstallConfig -Existing $ex -O $noOpt -Perm $perm0
$sv = @($r.Config.Rc.Servers)
Assert-Eq $sv.Count 2 '不是 hashtable 的項目被丟掉'
Assert-Eq $sv[0].Dir $pr 'main 在主目錄 → 專案根目錄'
Assert-Eq $sv[1].Dir (Join-Path $pr 'work') '其他伺服器在主目錄 → 根目錄\名稱'
Assert-Eq @($r.Notes).Count 2 '每一處更正都有說明'
$r = New-InstallConfig -Existing @{} -O (New-Opt @{ MainDir = 'D:\proj' }) -Perm $perm0
Assert-Eq $r.Config.Rc.Servers[0].Dir 'D:\proj' '-MainDir'
$ex = @{ Foo = 1; Remote = @{ Token = 'abc' }; Rc = @{ MaxProjects = 9; ExtraArgs = @('--verbose', '--x') } }
$r = New-InstallConfig -Existing $ex -O $noOpt -Perm $perm0
Assert-True ($r.Config.Foo -eq 1 -and $r.Config.Remote.Token -eq 'abc' -and $r.Config.Rc.MaxProjects -eq 9 -and @($r.Config.Rc.ExtraArgs).Count -eq 2) '使用者原有的設定原樣保留'
$r = New-InstallConfig -Existing @{} -O $noOpt -Perm @{ Mode = 'bypassPermissions'; Ask = $false; Consent = $true }
Assert-True ($r.Config.Rc.DefaultPermissionMode -eq 'bypassPermissions' -and $r.Config.Rc.BypassAccepted -eq $true) '同意免核准：記錄同意'
$r = New-InstallConfig -Existing @{} -O (New-Opt @{ NoDesktop = $true; NoRc = $true }) -Perm $perm0
Assert-True ($r.Config.Desktop.Enabled -eq $false -and $r.Config.Rc.Enabled -eq $false) '-NoDesktop／-NoRc'
$json = ConvertTo-Json -InputObject (New-InstallConfig -Existing @{} -O $noOpt -Perm $perm0).Config -Depth 30
$back = ConvertFrom-Json -InputObject $json
Assert-True (@($back.Rc.Servers).Count -eq 1 -and $back.Rc.Servers[0].Name -eq 'main') '寫成 JSON 再讀回：Servers 仍是陣列'

# ── 複製安裝檔 ──
$srcD = Join-Path $b1 'srcfiles'
New-Item -ItemType Directory -Path $srcD -Force | Out-Null
foreach ($f in $Script:InstallFiles) { Put-Text (Join-Path $srcD $f) "v1 $f" }
Put-Text (Join-Path $srcD 'unrelated.txt') 'x'
$Script:Unblocked = New-Object System.Collections.ArrayList
function Unblock-File { [CmdletBinding()] param([string]$LiteralPath) [void]$Script:Unblocked.Add($LiteralPath) }
$dst = Join-Path $b1 'dst'
$r = Copy-InstallFiles -From $srcD -To $dst
Assert-True ($r.copied.Count -eq $Script:InstallFiles.Count -and $r.missing.Count -eq 0 -and -not $r.same) '清單內的檔案全部複製'
Assert-True (-not (Test-Path -LiteralPath (Join-Path $dst 'unrelated.txt'))) '清單以外的檔案不複製'
Assert-Eq @(Get-ChildItem -LiteralPath $dst -Filter '*.new').Count 0 '沒有留下暫存檔'
Assert-Eq ([IO.File]::ReadAllText((Join-Path $dst 'guard.ps1'))) 'v1 guard.ps1' '內容正確'
Assert-True ($Script:Unblocked -notcontains (Join-Path $srcD 'unrelated.txt')) '不動別人的檔案（只處理自己的檔案）'
Assert-True ($Script:Unblocked -contains (Join-Path $dst 'guard.ps1') -and $Script:Unblocked -contains (Join-Path $srcD 'guard.ps1')) '來源與目的的檔案都解除網路封鎖'
Put-Text (Join-Path $srcD 'guard.ps1') 'v2'
[void](Copy-InstallFiles -From $srcD -To $dst)
Assert-Eq ([IO.File]::ReadAllText((Join-Path $dst 'guard.ps1'))) 'v2' '升級：覆蓋舊版'
Remove-Item -LiteralPath (Join-Path $srcD 'README.md') -Force
$r = Copy-InstallFiles -From $srcD -To (Join-Path $b1 'dst3')
Assert-True (($r.skipped -contains 'README.md') -and $r.missing.Count -eq 0) '選用檔案不存在：略過，不算缺檔'
Remove-Item -LiteralPath (Join-Path $srcD 'hiddenrun.cs') -Force
$dst2 = Join-Path $b1 'dst2'
$r = Copy-InstallFiles -From $srcD -To $dst2
Assert-True (($r.missing -contains 'hiddenrun.cs') -and -not (Test-Path -LiteralPath $dst2)) '缺必要檔：回報，且不建立目的資料夾'
$r = Copy-InstallFiles -From $dst -To $dst
Assert-True ($r.same -and $r.copied.Count -eq 0) '來源與目的相同：不複製'
Remove-Item function:\Unblock-File

# ── 捷徑內容 ──
$gh = Join-Path $b1 'gh'
$psx = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
$specs = @(Get-ShortcutSpecs -GuardHome $gh -PsExe $psx)
Assert-Eq $specs.Count 11 '捷徑數量'
Assert-Eq @($specs | ForEach-Object { $_.Name } | Select-Object -Unique).Count 11 '捷徑名稱不重複'
Assert-Eq @($specs | Where-Object { $_.Name -match '[\\/:*?"<>|]' }).Count 0 '名稱可以當檔名'
Assert-Eq (@($specs | Where-Object { $_.Name -eq 'ClaudeGuard 檢查並修復' })[0].Target) (Join-Path $gh 'Check-ClaudeGuard.cmd') '「檢查並修復」指向 Check-ClaudeGuard.cmd'
Assert-Eq (@($specs | Where-Object { $_.Name -eq 'ClaudeGuard 除錯包' })[0].Target) (Join-Path $gh 'Debug-ClaudeGuard.cmd') '「除錯包」指向 Debug-ClaudeGuard.cmd'
Assert-Eq (@($specs | Where-Object { $_.Name -eq '移除 ClaudeGuard' })[0].Target) (Join-Path $gh 'Uninstall-ClaudeGuard.cmd') '「移除」指向 Uninstall-ClaudeGuard.cmd'
$pz = @($specs | Where-Object { $_.Name -eq 'ClaudeGuard 暫停守護' })[0]
$a = Split-WinArgs $pz.Args
Assert-True ($pz.Target -eq (Join-Path $gh 'hiddenrun.exe') -and $a[0] -eq 'run' -and $a[1] -eq '--' -and $a[2] -ceq $psx -and $a -contains (Join-Path $gh 'guard.ps1') -and $a[$a.Count - 1] -eq 'pause' -and $a[$a.Count - 2] -eq '-Command') '暫停：經 hiddenrun 無視窗執行，指令 pause'
$dg = @($specs | Where-Object { $_.Name -eq 'ClaudeGuard 診斷報告' })[0]
$a = Split-WinArgs $dg.Args
Assert-True ($dg.Target -ceq $psx -and $a -contains '-NoExit' -and $a -contains 'Diag') '診斷報告：留著視窗'
$st = @($specs | Where-Object { $_.Name -eq 'ClaudeGuard 狀態' })[0]
Assert-True ($st.Args -eq ('"{0}"' -f (Join-Path $gh 'logs\status.txt'))) '狀態：用記事本開 status.txt'

# ── 問答與雜項 ──
function Read-Host { param($Prompt) return $Script:Answer }
if ([Environment]::UserInteractive) {
    Set-Variable -Name Opt -Value (New-Opt)
    foreach ($kv in @(@('y', $true), @('Y', $true), @('yes', $true), @('是', $true), @('好', $true), @('n', $false), @('no', $false), @('x', $false), @('', $false))) {
        $Script:Answer = $kv[0]
        Assert-Eq (Read-Answer '問題' $false) $kv[1] "回答「$($kv[0])」（預設否）"
    }
    $Script:Answer = ''
    Assert-Eq (Read-Answer '問題' $true) $true '直接按 Enter：用預設值'
}
Set-Variable -Name Opt -Value (New-Opt @{ Yes = $true })
$Script:Answer = 'y'
Assert-Eq (Read-Answer '問題' $false) $false '-Yes：不問，直接回預設值'
Remove-Item function:\Read-Host
$sr = Select-CheckResult @('noise', 5, @{ Counts = @{ FAIL = 1 }; Exit = 1 }, 'more')
Assert-Eq $sr.Exit 1 '從雜訊中挑出檢查結果'
Assert-True ($null -eq (Select-CheckResult @('a', 1))) '沒有結果物件：$null'
Assert-True ($null -eq (Select-CheckResult $null)) '$null：$null'
Say '' ; Say 'x' Green     # 不應丟出例外
Assert-Eq (Invoke-Soft '測試' { 42 }) 42 'Invoke-Soft：回傳區塊的輸出'
$Script:LogFile = Join-Path $tmp 'soft.log'
Assert-True ($null -eq (Invoke-Soft '測試' { throw 'boom' } 6>&1 | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })) 'Invoke-Soft：失敗只警告並回傳 $null'

# ── 啟動檔（純 ASCII、沒有 BOM、CRLF 由打包時轉換）──
foreach ($cmd in @('Install-ClaudeGuard.cmd', 'Check-ClaudeGuard.cmd', 'Debug-ClaudeGuard.cmd', 'Uninstall-ClaudeGuard.cmd')) {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $root $cmd))
    Assert-True (@($bytes | Where-Object { $_ -gt 127 }).Count -eq 0) "$cmd：純 ASCII"
    Assert-True (-not ($bytes.Count -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB)) "$cmd：沒有 BOM"
    $t = [Text.Encoding]::ASCII.GetString($bytes)
    Assert-True ($t.TrimStart().StartsWith('@echo off')) "$cmd：第一行 @echo off"
    Assert-True ($t -match '%\*') "$cmd：轉交額外參數"
    Assert-True ($t -match 'if not exist "%~dp0') "$cmd：找不到腳本時給訊息（在 zip 裡雙擊的情況）"
    Assert-True ($t -match '-ExecutionPolicy Bypass') "$cmd：不受執行原則限制"
}
$t = [IO.File]::ReadAllText((Join-Path $root 'Install-ClaudeGuard.cmd'))
Assert-True ($t -match 'install\.ps1" -Auto %\*') 'Install：執行 install.ps1 -Auto'
$t = [IO.File]::ReadAllText((Join-Path $root 'Check-ClaudeGuard.cmd'))
Assert-True ($t -match 'guard\.ps1" -Mode Check -Fix %\*') 'Check：執行 guard.ps1 -Mode Check -Fix'
$t = [IO.File]::ReadAllText((Join-Path $root 'Debug-ClaudeGuard.cmd'))
Assert-True ($t -match 'guard\.ps1" -Mode Debug %\*') 'Debug：執行 guard.ps1 -Mode Debug'
$t = [IO.File]::ReadAllText((Join-Path $root 'Uninstall-ClaudeGuard.cmd'))
$lastLine = @($t -split "`r?`n" | Where-Object { $_.Trim() })[-1]
Assert-True ($lastLine -match 'uninstall\.ps1" %\* & echo\. & pause & exit /b 0$') 'Uninstall：最後一行寫成一行（-Purge 會刪掉自己）'

# ── 整個安裝流程（外部動作都換成假的）──
Section 'install.ps1：整個流程'
& {
$Script:IC = New-Object 'System.Collections.Generic.List[string]'
$Script:FakeCli = ''
$Script:InstallYields = ''
$Script:FakeAuth = $true
$Script:LoginYields = $true
$Script:Answer = 'n'
$Script:BuildOk = $true
$Script:TasksFailed = 0
$Script:FakeService = $null
$Script:CheckResult = @{ Counts = @{ PASS = 12; WARN = 1; FAIL = 0; SKIP = 0; INFO = 3 }; Exit = 0 }
$Script:CheckThrows = $false
$Script:TasksThrow = $false
function Start-Transcript { [CmdletBinding()] param([string]$Path, [switch]$Force) [void]$Script:IC.Add('transcript-start'); [IO.File]::WriteAllText($Path, 'transcript') }
function Stop-Transcript { [void]$Script:IC.Add('transcript-stop') }
function Build-HiddenRun { param([string]$HomeDir) [void]$Script:IC.Add('build'); if ($Script:BuildOk) { return @{ ok = $true; msg = (Join-Path $HomeDir 'hiddenrun.exe') } } return @{ ok = $false; msg = 'compile failed: AV' } }
function Find-ClaudeCli { return $Script:FakeCli }
function Install-ClaudeCli { [void]$Script:IC.Add('cli-install'); $Script:FakeCli = $Script:InstallYields; return $Script:InstallYields }
function Get-AuthStatus { param([string]$Cli) return @{ ok = $Script:FakeAuth; method = 'claude.ai'; text = '' } }
function Invoke-CliLogin { param([string]$Cli) [void]$Script:IC.Add('login'); $Script:FakeAuth = $Script:LoginYields; return $Script:LoginYields }
function Get-Service { [CmdletBinding()] param([string]$Name) return $Script:FakeService }
function Register-GuardTasks { [void]$Script:IC.Add('tasks'); if ($Script:TasksThrow) { throw 'boom' } return $Script:TasksFailed }
function Invoke-GuardCheck {
    param([switch]$Fix, [int]$WaitMin = 10)
    [void]$Script:IC.Add("check:fix=$($Fix.IsPresent);wait=$($WaitMin);yes=$($Yes.IsPresent);console=$($Script:Console);mode=$($Script:Mode)")
    if ($Script:CheckThrows) { throw 'check exploded' }
    return $Script:CheckResult
}
function Start-GuardNow { [void]$Script:IC.Add('startnow') }
function Set-AcSleepNever { [void]$Script:IC.Add('sleep'); return @{ ok = $true; msg = '插電睡眠 30 分鐘 → 從不'; prevSec = 1800 } }
function New-InstallShortcuts { param($Specs, $Dir, $WorkDir) [void]$Script:IC.Add("shortcuts:$(@($Specs).Count)") }
function Read-Host { param($Prompt) [void]$Script:IC.Add("ask:$Prompt"); return $Script:Answer }
function Start-Process { [CmdletBinding()] param([string]$FilePath, [string]$Verb, [switch]$Wait, [switch]$PassThru, [string]$ArgumentList) [void]$Script:IC.Add('elevate'); return [pscustomobject]@{ ExitCode = 0 } }

function Reset-Case {
    $Script:IC.Clear()
    $Script:FakeCli = 'C:\fake\claude.exe'
    $Script:InstallYields = 'C:\fake\claude.exe'
    $Script:FakeAuth = $true
    $Script:LoginYields = $true
    $Script:Answer = 'n'
    $Script:BuildOk = $true
    $Script:TasksFailed = 0
    $Script:TasksThrow = $false
    $Script:FakeService = $null
    $Script:CheckThrows = $false
    $Script:CheckResult = @{ Counts = @{ PASS = 12; WARN = 1; FAIL = 0; SKIP = 0; INFO = 3 }; Exit = 0 }
    [void](New-InstEnv)
    $Script:SettingsPath = Get-ClaudeSettingsPath
}
function Run-Install {
    param([hashtable]$Over = @{})
    Set-Variable -Name Opt -Value (New-Opt $Over)     # Invoke-Install 以動態範圍讀取 $Opt
    $raw = @(Invoke-Install 6>&1)
    $Script:Out = (($raw | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData }) -join "`n")
    $Script:Code = [int]$raw[$raw.Count - 1]
}
function Get-CallIndex {
    param([string]$Prefix)
    for ($i = 0; $i -lt $Script:IC.Count; $i++) { if ($Script:IC[$i].StartsWith($Prefix)) { return $i } }
    return -1
}
function Get-HomeCfg { return (Read-JsonFile (Join-Path (Join-Path $env:LOCALAPPDATA 'ClaudeGuard') 'guard.json')) }
$savedMode = $Script:Mode
$savedConsole = $Script:Console

# A. 全新安裝、CLI 已登入、回答「否」
Reset-Case
Run-Install
$gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
Assert-Eq $Script:Code 0 'A：成功，結束碼 0'
Assert-True ($Script:Out -match '\[1/9\]' -and $Script:Out -match '\[9/9\]' -and $Script:Out -match '安裝完成') 'A：九個步驟都有顯示、結尾說完成'
Assert-Eq @($Script:IC | Where-Object { $_ -like 'ask:*' }).Count 1 'A：整個安裝只問一個問題'
$ix = @('build', 'tasks', 'check:', 'shortcuts:11') | ForEach-Object { Get-CallIndex $_ }
Assert-True ($ix[0] -ge 0 -and $ix[0] -lt $ix[1] -and $ix[1] -lt $ix[2] -and $ix[2] -lt $ix[3]) 'A：順序是 編譯 → 註冊排程 → 檢查並修復 → 捷徑'
Assert-True ($Script:IC -contains 'check:fix=True;wait=12;yes=True;console=True;mode=Check') 'A：檢查並修復（-Fix、最多 12 分鐘、一般提問當是、有視窗）'
Assert-True ($Script:IC -notcontains 'cli-install' -and $Script:IC -notcontains 'login' -and $Script:IC -notcontains 'elevate' -and $Script:IC -notcontains 'sleep') 'A：已有 CLI、已登入、沒有 CoworkVMService：不做多餘的事'
$cfg = Get-HomeCfg
Assert-Eq $cfg.Rc.DefaultPermissionMode 'default' 'A：回答否 → 每個動作在手機核准'
Assert-True (-not $cfg.Rc.BypassAccepted) 'A：沒有同意紀錄'
Assert-True (-not (Test-Path -LiteralPath (Get-ClaudeSettingsPath))) 'A：沒有動 Claude 的設定檔'
Assert-True ((Test-Path -LiteralPath (Join-Path $gh 'guard.ps1')) -and (Test-Path -LiteralPath (Join-Path $gh 'Check-ClaudeGuard.cmd')) -and (Test-Path -LiteralPath (Join-Path $gh 'install.ps1'))) 'A：檔案已複製到安裝位置'
Assert-True ($Script:IC -contains 'transcript-start' -and $Script:IC -contains 'transcript-stop') 'A：安裝紀錄有開始也有結束'
Assert-Eq @(Get-ChildItem -LiteralPath (Join-Path $gh 'logs') -Filter 'install-*.txt').Count 1 'A：留下安裝紀錄檔'
Assert-True ($Script:Mode -eq $savedMode -and $Script:Console -eq $savedConsole) 'A：結束後還原 Mode／Console'
Assert-True (Test-Path -LiteralPath (Join-Path $env:USERPROFILE 'ClaudeProjects')) 'A：建立 RC 專案資料夾'

# B. 回答「是」：settings.json 只多一行
Reset-Case
$Script:Answer = 'y'
Run-Install
Assert-Eq $Script:Code 0 'B：成功'
Assert-Eq (Get-ClaudeSettingBool $Script:ClaudeBypassKey) 'true' 'B：settings.json 沒有檔案時，建立並加入免核准設定'
$cfg = Get-HomeCfg
Assert-True ($cfg.Rc.DefaultPermissionMode -eq 'bypassPermissions' -and $cfg.Rc.BypassAccepted -eq $true -and $cfg.Install.BypassAddedByGuard -eq $true) 'B：記錄模式、同意、「是 ClaudeGuard 加的」'
Reset-Case
$Script:Answer = 'y'
$orig = "{`n  `"theme`": `"dark`",`n  `"env`": { `"FOO`": `"1`" },`n  `"permissions`": { `"allow`": [`"Read`"] }`n}`n"
Put-Text $Script:SettingsPath $orig
Run-Install
$new = [IO.File]::ReadAllText($Script:SettingsPath)
$stripped = (($new -split "`n") | Where-Object { $_ -notmatch 'skipDangerousModePermissionPrompt' }) -join "`n"
Assert-True ($new -match '"skipDangerousModePermissionPrompt":\s*true' -and $stripped -ceq $orig) 'B：既有 settings.json 只多了那一行，其餘逐字相同'
$bk = @(Get-ChildItem -LiteralPath (Join-Path (Join-Path $env:LOCALAPPDATA 'ClaudeGuard') 'backup-config') -Filter 'settings.json.*.bak' -ErrorAction SilentlyContinue)
Assert-True ($bk.Count -eq 1 -and [IO.File]::ReadAllText($bk[0].FullName) -ceq $orig) 'B：備份放在 ClaudeGuard 資料夾，內容與原檔相同'
Assert-True (@(Get-ChildItem -LiteralPath (Split-Path -Parent $Script:SettingsPath)).Count -eq 1) 'B：~/.claude 裡沒有多出任何檔案'
# settings.json 壞掉：不動它，但安裝照常完成
Reset-Case
$Script:Answer = 'y'
Put-Text $Script:SettingsPath '{ "theme": "dark", '
Run-Install
Assert-True ($Script:Code -eq 0 -and ([IO.File]::ReadAllText($Script:SettingsPath) -ceq '{ "theme": "dark", ')) 'B：settings.json 解析不了：原封不動，安裝繼續'
Assert-True ($Script:Out -match '沒有修改 settings.json') 'B：說明沒有修改的原因'
# 已經是 true：不動
Reset-Case
$Script:Answer = 'y'
Put-Text $Script:SettingsPath "{`n  `"skipDangerousModePermissionPrompt`": true`n}`n"
$before = [IO.File]::ReadAllText($Script:SettingsPath)
Run-Install
Assert-True ([IO.File]::ReadAllText($Script:SettingsPath) -ceq $before -and -not (Get-HomeCfg).Install.BypassAddedByGuard) 'B：本來就是 true：不修改，也不記成「ClaudeGuard 加的」'

# C. -Yes：不問；-AcceptBypass：不問但同意
Reset-Case
Run-Install @{ Yes = $true }
Assert-True (@($Script:IC | Where-Object { $_ -like 'ask:*' }).Count -eq 0 -and (Get-HomeCfg).Rc.DefaultPermissionMode -eq 'default') 'C：-Yes 不問，免核准視為否'
Reset-Case
Run-Install @{ Yes = $true; AcceptBypass = $true }
Assert-True (@($Script:IC | Where-Object { $_ -like 'ask:*' }).Count -eq 0 -and (Get-HomeCfg).Rc.DefaultPermissionMode -eq 'bypassPermissions' -and (Get-ClaudeSettingBool $Script:ClaudeBypassKey) -eq 'true') 'C：-AcceptBypass 不問，直接同意'
Reset-Case
Run-Install @{ PermissionMode = 'auto'; PermissionModeGiven = $true }
Assert-True (@($Script:IC | Where-Object { $_ -like 'ask:*' }).Count -eq 0 -and (Get-HomeCfg).Rc.DefaultPermissionMode -eq 'auto' -and -not (Test-Path -LiteralPath $Script:SettingsPath)) 'C：-PermissionMode auto：不問、不動 settings.json'

# D. CLI 與登入
Reset-Case
$Script:FakeCli = ''
$Script:FakeAuth = $false
Run-Install
$i1 = $Script:IC.IndexOf('cli-install')
$i2 = $Script:IC.IndexOf('login')
Assert-True ($i1 -ge 0 -and $i2 -gt $i1 -and $Script:Out -match '已登入 claude.ai' -and $Script:Code -eq 0) 'D：沒有 CLI → 安裝 → 沒登入 → 登入'
Reset-Case
$Script:FakeCli = ''
$Script:InstallYields = ''
Run-Install
Assert-True ($Script:IC -contains 'cli-install' -and $Script:IC -notcontains 'login' -and $Script:Out -match 'CLI 安裝沒有成功' -and $Script:IC -contains 'shortcuts:11') 'D：CLI 裝不起來：不登入，其餘照做（之後由檢查並修復再試）'
Reset-Case
$Script:FakeAuth = $false
$Script:LoginYields = $false
Run-Install
Assert-True ($Script:IC -contains 'login' -and $Script:Out -match '尚未登入' -and $Script:IC -contains 'tasks') 'D：登入沒成功：提示後繼續'
Reset-Case
$Script:FakeAuth = $null
Run-Install
Assert-True ($Script:IC -notcontains 'login') 'D：舊版 CLI 沒有 auth status：不強迫登入'
Reset-Case
Run-Install @{ NoRc = $true }
Assert-True ($Script:IC -notcontains 'cli-install' -and $Script:IC -notcontains 'login' -and (Get-HomeCfg).Rc.Enabled -eq $false -and @($Script:IC | Where-Object { $_ -like 'ask:*' }).Count -eq 0) 'D：-NoRc：不裝 CLI、不登入、不問免核准'

# E. 失敗與中斷
Reset-Case
$Script:BuildOk = $false
Run-Install
Assert-Eq $Script:Code 1 'E：編譯失敗：結束碼 1'
Assert-True ($Script:Out -match '安裝中斷' -and $Script:Out -match 'compile failed') 'E：顯示原因'
Assert-True ($Script:IC -notcontains 'tasks' -and $Script:IC -notcontains 'shortcuts:11' -and -not (Test-Path -LiteralPath (Join-Path (Join-Path $env:LOCALAPPDATA 'ClaudeGuard') 'guard.json'))) 'E：編譯失敗就停：不註冊排程、不寫設定'
Assert-True ($Script:IC -contains 'transcript-stop' -and $Script:Out -match '安裝紀錄') 'E：仍結束安裝紀錄並告訴使用者檔案在哪'
Reset-Case
$srcBackup = $src
$fakeSrc = Join-Path $tmp 'incomplete-src'
New-Item -ItemType Directory -Path $fakeSrc -Force | Out-Null
Put-Text (Join-Path $fakeSrc 'guard.ps1') 'x'
$src = $fakeSrc
Run-Install
$src = $srcBackup
Assert-True ($Script:Code -eq 1 -and $Script:Out -match '安裝檔不完整' -and $Script:Out -match 'hiddenrun\.cs' -and $Script:IC -notcontains 'build') 'E：安裝檔不完整：講清楚缺什麼並停止'
Reset-Case
$Script:CheckResult = @{ Counts = @{ PASS = 9; WARN = 2; FAIL = 2; SKIP = 0; INFO = 1 }; Exit = 1 }
Run-Install
Assert-True ($Script:Code -eq 1 -and $Script:Out -match '還有 2 項沒通過' -and $Script:IC -contains 'shortcuts:11') 'E：檢查還有失敗項：結束碼 1，但捷徑照建'
Reset-Case
$Script:CheckThrows = $true
Run-Install
Assert-True ($Script:Code -eq 1 -and $Script:Out -match '檢查並修復 失敗：check exploded' -and $Script:Out -match '沒有跑完' -and $Script:IC -contains 'shortcuts:11') 'E：檢查過程丟出例外：不中斷安裝，結束碼 1'
Reset-Case
$Script:TasksFailed = 2
Run-Install
Assert-True ($Script:Code -eq 0 -and $Script:Out -match '有 2 項沒註冊成功' -and ($Script:IC | Where-Object { $_ -like 'check:*' })) 'E：部分排程註冊失敗：提示後交給檢查並修復'
Reset-Case
$Script:TasksThrow = $true
Run-Install
Assert-True ($Script:Code -eq 0 -and $Script:Out -match '註冊排程工作 失敗：boom' -and $Script:Out -match '有 1 項沒註冊成功' -and ($Script:IC | Where-Object { $_ -like 'check:*' })) 'E：註冊排程丟出例外：不中斷'
Reset-Case
Run-Install @{ SkipCheck = $true }
Assert-True ($Script:Code -eq 0 -and $Script:IC -contains 'startnow' -and @($Script:IC | Where-Object { $_ -like 'check:*' }).Count -eq 0 -and $Script:Out -match '已略過最後檢查') 'E：-SkipCheck：只啟動，不做最後檢查'

# F. 提權小幫手與電源
Reset-Case
$Script:FakeService = [pscustomobject]@{ Name = 'CoworkVMService' }
Run-Install
Assert-True ($Script:IC -contains 'elevate') 'F：有 CoworkVMService：安裝提權小幫手'
Reset-Case
$Script:FakeService = [pscustomobject]@{ Name = 'CoworkVMService' }
Run-Install @{ NoElevated = $true }
Assert-True ($Script:IC -notcontains 'elevate') 'F：-NoElevated：不安裝'
Reset-Case
Run-Install @{ DisableSleepOnAC = $true }
Assert-True ($Script:IC -contains 'sleep' -and (Get-HomeCfg).Install.PrevAcSleepSec -eq 1800) 'F：-DisableSleepOnAC：關閉插電睡眠並記下原本的值（移除時還原）'

# G. 重新安裝（升級）保留使用者設定
Reset-Case
$gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
New-Item -ItemType Directory -Path $gh -Force | Out-Null
Put-Text (Join-Path $gh 'guard.json') (ConvertTo-Json -InputObject @{ SyncDir = ''; Foo = 1; Remote = @{ Token = 'abc' }; Rc = @{ MaxProjects = 9; DefaultPermissionMode = 'plan' } } -Depth 5)
Run-Install
$cfg = Get-HomeCfg
Assert-True ($cfg.Foo -eq 1 -and $cfg.Remote.Token -eq 'abc' -and $cfg.Rc.MaxProjects -eq 9 -and $cfg.Rc.DefaultPermissionMode -eq 'plan' -and $cfg.SyncDir -eq '') 'G：升級保留原有設定'
Assert-Eq @($Script:IC | Where-Object { $_ -like 'ask:*' }).Count 0 'G：自訂模式（plan）不再問'
Reset-Case
$gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
New-Item -ItemType Directory -Path $gh -Force | Out-Null
Put-Text (Join-Path $gh 'guard.json') (ConvertTo-Json -InputObject @{ Rc = @{ DefaultPermissionMode = 'bypassPermissions' } } -Depth 5)
Run-Install
$cfg = Get-HomeCfg
Assert-True ($cfg.Rc.DefaultPermissionMode -eq 'default' -and -not $cfg.Rc.BypassAccepted -and @($Script:IC | Where-Object { $_ -like 'ask:*' }).Count -eq 1) 'G：舊設定是免核准但沒有同意紀錄，回答否 → 降為 default'
Reset-Case
$gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
New-Item -ItemType Directory -Path $gh -Force | Out-Null
Put-Text (Join-Path $gh 'guard.json') '{ this is not json'
Run-Install
Assert-True (@(Get-ChildItem -LiteralPath $gh -Filter 'guard.json.bad-*').Count -eq 1 -and (Get-HomeCfg).Rc.DefaultPermissionMode -eq 'default' -and $Script:Out -match '無法解析') 'G：壞掉的 guard.json 改名保留，重新建立'

# H. 雲端同步資料夾與專案資料夾
Reset-Case
$od = Join-Path (Split-Path -Parent $env:USERPROFILE) 'OneDrive'
New-Item -ItemType Directory -Path $od -Force | Out-Null
[Environment]::SetEnvironmentVariable('OneDrive', $od)
Run-Install
$syncHost = Join-Path (Join-Path $od 'ClaudeGuard') $env:COMPUTERNAME
Assert-True ((Get-HomeCfg).SyncDir -eq (Join-Path $od 'ClaudeGuard') -and (Test-Path -LiteralPath (Join-Path $syncHost 'inbox')) -and $Script:Out -match '自動找到的雲端資料夾') 'H：自動使用 OneDrive，建立 inbox，並說明可以關掉'
Reset-Case
Run-Install @{ ProjectsRoot = $env:USERPROFILE }
Assert-True ((Get-HomeCfg).Rc.ProjectsRoot -eq (Join-Path $env:USERPROFILE 'ClaudeProjects') -and $Script:Out -match '不能是使用者主目錄') 'H：專案根目錄是主目錄：改用子資料夾並說明'

# 不同次安裝之間不殘留狀態
Reset-Case
Run-Install
Assert-True ($Script:Code -eq 0 -and $Script:Out -match '\[1/9\]') '連續執行第二次：步驟編號重新計算'
}

foreach ($n in $envNames) { [Environment]::SetEnvironmentVariable($n, $envBackup[$n]) }
}
Reset-Env

# ── uninstall.ps1（移除）────────────────────────────────────────────────
Section 'uninstall.ps1：移除'
if ($isWin) { Write-Host '  （略過：這一組用假的 powercfg 與假的排程命令，只在非 Windows 上執行）' -ForegroundColor DarkGray }
else {
& {
$uninstall = Join-Path $root 'uninstall.ps1'
$envNames = @('LOCALAPPDATA', 'APPDATA', 'USERPROFILE', 'ProgramFiles', 'TEMP', 'WINDIR')
$envBackup = @{}
foreach ($n in $envNames) { $envBackup[$n] = [Environment]::GetEnvironmentVariable($n) }
# 假命令是在 uninstall.ps1 執行期間被呼叫的：這時 $Script: 指的是 uninstall.ps1 自己的範圍，讀不到這裡的變數。
# 所以共用狀態放在一個物件（$CgU）裡，假命令用不加範圍前綴的名稱去找（沿呼叫鏈往上找得到）。
$CgU = @{
    N = 0
    Calls = (New-Object 'System.Collections.Generic.List[string]')
    Tasks = (New-Object 'System.Collections.Generic.List[string]')
    Answers = (New-Object 'System.Collections.Generic.Queue[string]')
    Out = ''; Err = ''; Code = 0; PcLog = ''; SetWithTrue = ''
}
function Set-UTasks { param([string[]]$Names) $CgU.Tasks.Clear(); foreach ($n in $Names) { $CgU.Tasks.Add($n) } }
$origSettings = "{`n  `"theme`": `"dark`",`n  `"env`": { `"FOO`": `"1`" }`n}`n"

# 排程與提權的假命令（簡單函式：-ErrorAction、-Confirm 之類多出的參數會落進 $args）
function Get-ScheduledTask { param([string]$TaskName) foreach ($t in $CgU.Tasks) { if ($t -like $TaskName) { [pscustomobject]@{ TaskName = $t } } } }
function Disable-ScheduledTask { param([string]$TaskName) [void]$CgU.Calls.Add("disable:$TaskName") }
function Stop-ScheduledTask { param([string]$TaskName) [void]$CgU.Calls.Add("stop:$TaskName") }
function Unregister-ScheduledTask { param([string]$TaskName) [void]$CgU.Calls.Add("unregister:$TaskName") }
function Start-Process { param([string]$FilePath, [string]$Verb, [string]$ArgumentList) [void]$CgU.Calls.Add("startproc:${Verb}:$ArgumentList") }
function Read-Host { param($Prompt) [void]$CgU.Calls.Add("ask:$Prompt"); if ($CgU.Answers.Count -gt 0) { return $CgU.Answers.Dequeue() } return '' }

function Put-UText {
    param([string]$Path, [string]$Text)
    $d = Split-Path -Parent $Path
    if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
# 每個案例用全新的環境（使用者資料夾、ProgramFiles、WINDIR…）
function New-UEnv {
    $CgU.N++
    $b = Join-Path $tmp ('un' + $CgU.N)
    foreach ($kv in @(@('LOCALAPPDATA', 'local'), @('USERPROFILE', 'home'), @('APPDATA', 'roaming'), @('ProgramFiles', 'pf'), @('TEMP', 'temp'), @('WINDIR', 'win'))) {
        $p = Join-Path $b $kv[1]
        New-Item -ItemType Directory -Path $p -Force | Out-Null
        [Environment]::SetEnvironmentVariable($kv[0], $p)
    }
    $CgU.Calls.Clear()
    $CgU.Answers.Clear()
    $CgU.Tasks.Clear()
    $CgU.PcLog = ''
    return $b
}
# 假的 powercfg.exe（shell 腳本）：記錄收到的參數；/query 回傳 AC／DC 睡眠秒數
function New-UFakePowercfg {
    param([int64]$Ac, [int64]$Dc = 1800)
    $dir = $env:WINDIR
    $CgU.PcLog = Join-Path $dir 'powercfg.log'
    $state = Join-Path $dir 'powercfg.state'
    $q = "  Power Setting GUID: 29f6c1db-86da-48c5-9fdb-f2b67b1f44da  (Sleep after)`n    Minimum Possible Setting: 0x00000000`n    Maximum Possible Setting: 0xffffffff`n    Possible Settings increment: 0x00000001`n    Current AC Power Setting Index: 0x{0:x8}`n    Current DC Power Setting Index: 0x{1:x8}`n" -f $Ac, $Dc
    Put-UText $state $q
    $sh = @'
#!/bin/sh
echo "$@" >> "__LOG__"
if [ "$1" = "/query" ]; then cat "__STATE__"; fi
exit 0
'@
    $sh = ($sh -replace "`r`n", "`n").Replace('__LOG__', $CgU.PcLog).Replace('__STATE__', $state)
    $exe = Join-Path $dir 'System32\powercfg.exe'
    Put-UText $exe $sh
    & chmod +x $exe
}
function Get-UPcLog { if ($CgU.PcLog -and (Test-Path -LiteralPath $CgU.PcLog)) { return [IO.File]::ReadAllText($CgU.PcLog) } return '' }
# 已安裝的狀態：guard.json（Install 記錄）、RC 監督記錄、開始功能表捷徑、~/.claude/settings.json
function New-UInstalled {
    param([bool]$BypassAdded = $true, [int]$PrevSleep = 1800, [bool]$SettingTrue = $true)
    $gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
    foreach ($d in @('rc', 'logs', 'state')) { New-Item -ItemType Directory -Path (Join-Path $gh $d) -Force | Out-Null }
    Put-UText (Join-Path $gh 'guard.json') (ConvertTo-Json -InputObject @{ Install = @{ BypassAddedByGuard = $BypassAdded; PrevAcSleepSec = $PrevSleep } } -Depth 5)
    Put-UText (Join-Path (Join-Path $gh 'rc') 'main.run') "supervisor=999999`nstate=running`n"
    Put-UText (Join-Path (Join-Path $gh 'logs') 'guard.log') 'log'
    $programs = [Environment]::GetFolderPath('Programs')
    if (-not $programs) { $programs = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs' }
    Put-UText (Join-Path (Join-Path $programs 'ClaudeGuard') 'a.lnk') 'x'
    $sp = Get-ClaudeSettingsPath
    Put-UText $sp $origSettings
    $CgU.SetWithTrue = $origSettings
    if ($SettingTrue) {
        $saved = $Script:P
        $Script:P = @{ Home = $gh }          # 這一步的備份放進這個案例自己的資料夾
        try { $r = Set-ClaudeSettingBool -Key $Script:ClaudeBypassKey -Value $true }
        finally { $Script:P = $saved }
        if (-not $r.ok) { throw "測試前置失敗：$($r.reason)" }
        $CgU.SetWithTrue = [IO.File]::ReadAllText($sp)
    }
}
function Run-Uninstall {
    param([hashtable]$P = @{}, [string]$Path = $uninstall)
    $CgU.Calls.Clear()
    $CgU.Err = ''
    $CgU.Out = ''
    $global:LASTEXITCODE = -99
    Push-Location -Path $tmp
    try {
        $raw = @(& $Path -NoRelaunch @P 6>&1)
        $CgU.Code = $global:LASTEXITCODE
        $CgU.Out = (($raw | ForEach-Object { if ($_ -is [System.Management.Automation.InformationRecord]) { [string]$_.MessageData } else { [string]$_ } }) -join "`n")
    }
    catch { $CgU.Err = $_.Exception.Message + ' @ ' + ([string]$_.ScriptStackTrace -replace "`r?`n", ' | ') }
    finally { Pop-Location }
}
function Get-UCalls { param([string]$Prefix) return (@($CgU.Calls | Where-Object { $_ -like "$Prefix*" } | Sort-Object) -join ',') }
function Get-UFiles { param([string]$Dir) return ((Get-ChildItem -LiteralPath $Dir -Force | ForEach-Object { $_.Name } | Sort-Object) -join ',') }
$taskSet = @('ClaudeGuard-Patrol', 'ClaudeGuard-Event', 'ClaudeGuard-Gate', 'ClaudeGuard-Crash', 'ClaudeGuard-RC-main', 'ClaudeGuard-Elevated', 'OtherTask')
$trueLine = '"skipDangerousModePermissionPrompt": true'
$falseLine = '"skipDangerousModePermissionPrompt": false'

# A. 完整移除（-Yes，保留資料）
[void](New-UEnv)
New-UFakePowercfg -Ac 0
New-UInstalled
Set-UTasks $taskSet
$gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
$sp = Get-ClaudeSettingsPath
$claudeFiles = Get-UFiles (Split-Path -Parent $sp)
Run-Uninstall @{ Yes = $true }
Assert-True ($CgU.Err -eq '') "A：沒有例外 $($CgU.Err)"
Assert-Eq (Get-UCalls 'disable:') 'disable:ClaudeGuard-Crash,disable:ClaudeGuard-Event,disable:ClaudeGuard-Gate,disable:ClaudeGuard-Patrol' 'A：先停用巡檢類工作（不含 RC 與提權工作）'
Assert-Eq (Get-UCalls 'unregister:') 'unregister:ClaudeGuard-Crash,unregister:ClaudeGuard-Event,unregister:ClaudeGuard-Gate,unregister:ClaudeGuard-Patrol,unregister:ClaudeGuard-RC-main' 'A：移除所有 ClaudeGuard 工作，不碰其他工作；提權工作留給提權部分'
Assert-True ($CgU.Calls -contains 'stop:ClaudeGuard-RC-main') 'A：移除前先停止 RC 工作'
Assert-True (@($CgU.Calls | Where-Object { $_ -like 'startproc:RunAs:*-ElevatedPart*' }).Count -eq 1) 'A：以系統管理員身分另外移除提權小幫手'
Assert-True (Test-Path -LiteralPath (Join-Path (Join-Path $gh 'rc') 'main.stop')) 'A：請 RC 監督程式優雅停止（.stop 檔）'
$programs = [Environment]::GetFolderPath('Programs')
if (-not $programs) { $programs = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs' }
Assert-True (-not (Test-Path -LiteralPath (Join-Path $programs 'ClaudeGuard'))) 'A：開始功能表捷徑已移除'
Assert-True ((Get-UPcLog) -match '/change standby-timeout-ac 30') 'A：插電睡眠還原成 30 分鐘（安裝前的值）'
Assert-True ($CgU.Out -match '已還原插電睡眠：30 分鐘') 'A：說明睡眠已還原'
$after = [IO.File]::ReadAllText($sp)
Assert-True ($after -ceq $CgU.SetWithTrue.Replace($trueLine, $falseLine) -and (Get-ClaudeSettingBool $Script:ClaudeBypassKey) -eq 'false') 'A：settings.json 只有免核准那一個值 true → false，其餘逐字相同'
$bks = @(Get-ChildItem -LiteralPath (Join-Path $gh 'backup-config') -Filter 'settings.json.*.bak' -ErrorAction SilentlyContinue | Where-Object { [IO.File]::ReadAllText($_.FullName) -ceq $CgU.SetWithTrue })
Assert-True ($bks.Count -ge 1) 'A：還原前先備份（備份在 ClaudeGuard 自己的資料夾，內容是還原前的原樣）'
Assert-Eq (Get-UFiles (Split-Path -Parent $sp)) $claudeFiles 'A：~/.claude 裡沒有多出或少掉任何檔案'
Assert-True ((Test-Path -LiteralPath $gh) -and $CgU.Out -match '保留') 'A：預設保留設定與紀錄'
Assert-True ($CgU.Out -match '都沒有動過') 'A：提醒 Claude 本身沒有被動到'

# B. -Purge：連資料一起刪；免核准設定仍先還原
[void](New-UEnv)
New-UFakePowercfg -Ac 0
New-UInstalled
Set-UTasks @('ClaudeGuard-Patrol')
$gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
Run-Uninstall @{ Yes = $true; Purge = $true }
Assert-True ($CgU.Err -eq '' -and -not (Test-Path -LiteralPath $gh) -and $CgU.Out -match '已刪除') 'B：-Purge：ClaudeGuard 資料夾已刪除'
Assert-Eq (Get-ClaudeSettingBool $Script:ClaudeBypassKey) 'false' 'B：Purge 之前已還原免核准設定'

# C. -KeepBypass：保留免核准設定，睡眠照常還原
[void](New-UEnv)
New-UFakePowercfg -Ac 0
New-UInstalled
Run-Uninstall @{ Yes = $true; KeepBypass = $true }
Assert-True ($CgU.Err -eq '' -and ([IO.File]::ReadAllText((Get-ClaudeSettingsPath)) -ceq $CgU.SetWithTrue)) 'C：-KeepBypass：settings.json 完全不動'
Assert-True ($CgU.Out -match '依你的選擇保留' -and (Get-UPcLog) -match '/change standby-timeout-ac 30') 'C：提醒保留了該設定；睡眠仍還原'

# D. 免核准設定不是 ClaudeGuard 加的：即使指定 -RevertBypass 也不動
[void](New-UEnv)
New-UFakePowercfg -Ac 0
New-UInstalled -BypassAdded $false
Run-Uninstall @{ Yes = $true; RevertBypass = $true }
Assert-True ($CgU.Err -eq '' -and ([IO.File]::ReadAllText((Get-ClaudeSettingsPath)) -ceq $CgU.SetWithTrue)) 'D：使用者自己設的 true：不動'
[void](New-UEnv)
New-UFakePowercfg -Ac 0
New-UInstalled -BypassAdded $true -SettingTrue $false
Run-Uninstall @{ Yes = $true }
Assert-True ($CgU.Err -eq '' -and ([IO.File]::ReadAllText((Get-ClaudeSettingsPath)) -ceq $origSettings)) 'D：記錄說是 ClaudeGuard 加的、但檔案裡已沒有那一行：不新增任何東西'

# E. 睡眠：只在目前仍是「從不」時才還原
[void](New-UEnv)
New-UFakePowercfg -Ac 900
New-UInstalled
Run-Uninstall @{ Yes = $true }
Assert-True ($CgU.Err -eq '' -and (Get-UPcLog) -notmatch '/change') 'E：使用者後來自己改過睡眠時間：不動'
[void](New-UEnv)
New-UFakePowercfg -Ac 0
New-UInstalled -PrevSleep -1
Run-Uninstall @{ Yes = $true }
Assert-True ($CgU.Err -eq '' -and (Get-UPcLog) -eq '') 'E：安裝時沒有改過睡眠：完全不呼叫 powercfg'

# F. 互動：回答「否」就取消，什麼都不動
[void](New-UEnv)
New-UFakePowercfg -Ac 0
New-UInstalled
Set-UTasks $taskSet
$gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
$CgU.Answers.Enqueue('n')
Run-Uninstall @{}
Assert-True ($CgU.Err -eq '' -and $CgU.Code -eq 0 -and $CgU.Out -match '已取消') 'F：回答否 → 已取消，結束碼 0'
Assert-True ((Get-UCalls 'disable:') -eq '' -and (Get-UCalls 'unregister:') -eq '' -and (Test-Path -LiteralPath $gh) -and ([IO.File]::ReadAllText((Get-ClaudeSettingsPath)) -ceq $CgU.SetWithTrue)) 'F：取消時排程、檔案、settings.json 都沒動'
Assert-Eq @($CgU.Calls | Where-Object { $_ -like 'ask:*' }).Count 1 'F：只問了一個問題'

# G. 互動：確認移除、不刪資料、不還原免核准
[void](New-UEnv)
New-UFakePowercfg -Ac 0
New-UInstalled
Set-UTasks $taskSet
$gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
foreach ($a in @('y', 'n', 'n')) { $CgU.Answers.Enqueue($a) }
Run-Uninstall @{}
Assert-True ($CgU.Err -eq '' -and (Get-UCalls 'unregister:') -match 'ClaudeGuard-Patrol' -and (Test-Path -LiteralPath $gh)) 'G：確認移除、不刪資料'
Assert-True (([IO.File]::ReadAllText((Get-ClaudeSettingsPath)) -ceq $CgU.SetWithTrue) -and @($CgU.Calls | Where-Object { $_ -like 'ask:*' }).Count -eq 3) 'G：三個問題（確認／刪資料／還原免核准），答否 → settings.json 不動'

# H. 互動：確認、刪資料、免核准直接按 Enter（預設還原）
[void](New-UEnv)
New-UFakePowercfg -Ac 0
New-UInstalled
$gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
foreach ($a in @('y', 'y', '')) { $CgU.Answers.Enqueue($a) }
Run-Uninstall @{}
Assert-True ($CgU.Err -eq '' -and -not (Test-Path -LiteralPath $gh) -and (Get-ClaudeSettingBool $Script:ClaudeBypassKey) -eq 'false') 'H：刪資料，免核准那題預設「是」→ 還原'

# I. 找不到共用工具（只有 uninstall.ps1 單獨一份）：略過系統設定還原，其餘照做
$b = New-UEnv
New-UFakePowercfg -Ac 0
New-UInstalled
Set-UTasks $taskSet
$lonely = Join-Path $b 'lonely'
New-Item -ItemType Directory -Path $lonely -Force | Out-Null
Copy-Item -LiteralPath $uninstall -Destination (Join-Path $lonely 'uninstall.ps1')
Run-Uninstall @{ Yes = $true } (Join-Path $lonely 'uninstall.ps1')
Assert-True ($CgU.Err -eq '' -and (Get-UCalls 'unregister:') -match 'ClaudeGuard-RC-main' -and (Get-UPcLog) -eq '' -and ([IO.File]::ReadAllText((Get-ClaudeSettingsPath)) -ceq $CgU.SetWithTrue)) 'I：沒有 guard.ps1：仍移除排程，但不碰睡眠與 settings.json'

# J. 提權部分（以系統管理員身分另行執行的那一段）
[void](New-UEnv)
$pf = Join-Path $env:ProgramFiles 'ClaudeGuard'
Put-UText (Join-Path $pf 'elevated.ps1') 'x'
Run-Uninstall @{ ElevatedPart = $true }
Assert-True ($CgU.Err -eq '' -and $CgU.Code -eq 0 -and -not (Test-Path -LiteralPath $pf) -and $CgU.Calls -contains 'unregister:ClaudeGuard-Elevated' -and (Get-UCalls 'disable:') -eq '') 'J：提權部分只移除提權工作與 Program Files 的小幫手'

# K. RC 監督程式還活著：等它結束（最多 45 秒）才繼續
[void](New-UEnv)
New-UFakePowercfg -Ac 0
New-UInstalled
$gh = Join-Path $env:LOCALAPPDATA 'ClaudeGuard'
$proc = [Diagnostics.Process]::Start('sleep', '1')
Put-UText (Join-Path (Join-Path $gh 'rc') 'main.run') "supervisor=$($proc.Id)`nstate=running`n"
Run-Uninstall @{ Yes = $true }
$exited = $proc.HasExited
if (-not $exited) { try { $proc.Kill() } catch { $null = $_ } }
Assert-True ($CgU.Err -eq '' -and $exited -and $CgU.Out -match '停止 RC 伺服器中') 'K：等監督程式結束後才移除'

foreach ($n in $envNames) { [Environment]::SetEnvironmentVariable($n, $envBackup[$n]) }
}
}
Reset-Env

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($Script:Fail -eq 0) { Write-Host "全部通過：$($Script:Pass) 項" -ForegroundColor Green; exit 0 }
Write-Host "失敗 $($Script:Fail) 項，通過 $($Script:Pass) 項" -ForegroundColor Red
exit 1
