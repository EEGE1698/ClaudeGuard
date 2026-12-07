#Requires -Version 5.1
<#
  elevated.ps1 - ClaudeGuard 提權小幫手

  由排程工作「ClaudeGuard-Elevated」以最高權限、按需執行。
  安裝時放在 %ProgramFiles%\ClaudeGuard（一般使用者無法修改），避免被竄改後拿來提權。
  只接受白名單動作：停止 / 啟動 / 查詢白名單內的服務。

  請求檔：%LOCALAPPDATA%\ClaudeGuard\elevated\request.json   {"id","action","name","at"}
  回應檔：%LOCALAPPDATA%\ClaudeGuard\elevated\response.json  {"id","ok","message"}
  紀錄檔：與本檔同資料夾的 elevated.log（一般使用者不可寫）
#>
$ErrorActionPreference = 'Stop'

$AllowedServices = @('CoworkVMService')
$AllowedActions = @('StopService', 'StartService', 'QueryService')

$base = Join-Path $env:LOCALAPPDATA 'ClaudeGuard\elevated'
$reqPath = Join-Path $base 'request.json'
$respPath = Join-Path $base 'response.json'
$logPath = Join-Path $PSScriptRoot 'elevated.log'
$id = ''

function Write-ElevLog {
    param([string]$Msg)
    try {
        if ((Test-Path -LiteralPath $logPath) -and (Get-Item -LiteralPath $logPath).Length -gt 1MB) { Remove-Item -LiteralPath $logPath -Force }
        Add-Content -LiteralPath $logPath -Value ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg) -Encoding UTF8
    }
    catch { }
}

function Test-Reparse {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    return ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0
}

function Write-Response {
    param([hashtable]$Obj)
    # 先刪再以 CreateNew 建立：即使原本是符號連結也不會被導向別處
    if (Test-Path -LiteralPath $respPath) { Remove-Item -LiteralPath $respPath -Force }
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes((ConvertTo-Json -InputObject $Obj -Compress))
    $fs = [IO.File]::Open($respPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
}

try {
    foreach ($p in @((Split-Path -Parent $base), $base, $reqPath)) {
        if (Test-Reparse $p) { throw "拒絕：$p 是重新導向點（符號連結或接合點）" }
    }
    $raw = [IO.File]::ReadAllText($reqPath, [Text.Encoding]::UTF8)
    if ($raw.Length -gt 4096) { throw '請求檔過大' }
    $req = ConvertFrom-Json -InputObject $raw
    $id = [string]$req.id
    $action = [string]$req.action
    $name = [string]$req.name
    if ($id -notmatch '^[0-9a-f]{32}$') { throw 'id 格式錯誤' }
    if ($AllowedActions -notcontains $action) { throw "不允許的動作：$action" }
    if ($AllowedServices -notcontains $name) { throw "不允許的服務：$name" }
    $age = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [int64]$req.at
    if ($age -gt 300 -or $age -lt -60) { throw '請求已過期' }

    $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Response @{ id = $id; ok = $true; message = "服務 $name 不存在" }
        Write-ElevLog "$action $name：服務不存在"
        return
    }
    switch ($action) {
        'StopService' {
            Stop-Service -Name $name -Force -ErrorAction Stop
            $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
        }
        'StartService' {
            Start-Service -Name $name -ErrorAction Stop
            $svc.WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
        }
        'QueryService' { }
    }
    $svc.Refresh()
    Write-ElevLog "$action $name → $($svc.Status)"
    Write-Response @{ id = $id; ok = $true; message = "$action $name：$($svc.Status)" }
}
catch {
    Write-ElevLog "錯誤：$($_.Exception.Message)"
    try { Write-Response @{ id = $id; ok = $false; message = $_.Exception.Message } } catch { }
}
finally {
    Remove-Item -LiteralPath $reqPath -Force -ErrorAction SilentlyContinue
}
