# ClaudeGuard

### 讓 Windows 上的 Claude Desktop 與 Claude Code 遠端控制自己維持在線

![platform](https://img.shields.io/badge/platform-Windows%2010%20%2F%2011-0078d4) ![powershell](https://img.shields.io/badge/Windows%20PowerShell-5.1-5391fe) ![version](https://img.shields.io/badge/version-0.3.0-2ea44f)

**[功能](#功能)** · **[系統需求](#系統需求)** · **[安裝與移除](#安裝與移除)** · **[安裝會動到什麼](#安裝會動到什麼)** · **[已知限制](#已知限制)** · **[文件](#文件)**

---

## 介紹

人不在電腦前，Claude Desktop 或 Claude Code 的遠端控制（Remote Control，簡稱 RC）掛了、被更新重啟打斷、被睡眠中斷，就只能等人回來處理。ClaudeGuard 用 PowerShell 腳本加 Windows 工作排程器，把這些情況自動接起來。

平常沒有常駐程式，由排程器在需要時喚醒：

- 每 20 分鐘巡檢一次
- 登入、解鎖、遠端桌面連線、睡眠喚醒時
- `claude.exe` 當掉或無回應時
- 雲端同步資料夾收到指令時

發現異常就進入修復迴圈，直到 Desktop 與所有 RC 伺服器連續兩輪檢查通過，或收到暫停指令。

## 功能

下面依痛點列出做法；實作在 `guard.ps1`（巡檢與修復）、`hiddenrun.cs`（RC 小幫手）、`install.ps1`（安裝）與 `tests/guard.tests.ps1`（測試）。數字是預設值，都可以在設定檔改。

- **掛了沒人處理** — 巡檢 Desktop 與 RC 伺服器，不正常就重啟或修復。Desktop 的修復分五階，一階比一階重，會破壞狀態的動作之間有冷卻（預設 3 分鐘；重新安裝 30 分鐘、深度修復 60 分鐘），避免反覆重裝。RC 伺服器由小幫手 `hiddenrun` 監督，跟 Desktop 的更新週期脫鉤；RC 重啟有退避，每小時最多重啟 6 次，並定期做端到端檢查（預設每 6 小時）。
- **更新被誤判成當機** — Desktop 自己更新、重啟的那段時間給寬限期：從日誌認出更新徵兆（如 `quitAndInstall`、`update-downloaded`）和更新程式的行程（`Update.exe`、Squirrel），預設寬限 20 分鐘、最長等 45 分鐘，不當成當機處理。
- **修復時打斷正在做的事** — 重啟 Desktop 之前先等閒置：Desktop 行程的 CPU 低於 5%，而且最新的對話紀錄超過 60 秒沒更新；最多等 10 分鐘，逾時就照常修復。
- **深度修復怕搞丟資料** — 先建立原狀態快照，快取先搬進快照資料夾（搬不動的才直接清除），預設不重設 AppData；磁碟剩餘不足 5 GB 就略過、只輸出診斷；只保留最近 3 份快照；`DeepRepair.Armed` 設成 `false` 就只做快照。
- **不知道哪裡壞** — 雙擊 `Check-ClaudeGuard.cmd`，依序檢查排程、設定、Claude 的檔案與 RC 連線；加 `-Fix` 會自動修復並再檢查，需要人操作的步驟會在視窗裡引導。檢查時替 Claude 的設定檔各留一份「最近完好」複本。
- **人不在，手機下指令** — 在 OneDrive 或 Dropbox 的同步資料夾裡放指令（例如暫停、重啟 RC），電腦自動執行並回報狀態。
- **請人幫忙看問題，又怕洩漏** — 雙擊 `Debug-ClaudeGuard.cmd` 打包除錯報告，會先遮蔽 token、email 與登入帳號再給你。
- **重複安裝、動到設定** — 一鍵安裝，重複執行也安全（再跑一次就是修復或升級），整個過程只會問一個問題（免核准模式，預設「否」）。

## 系統需求

| 項目 | 需求 | 備註 |
|---|---|---|
| 作業系統 | Windows 10 或 11 | 用內建的 Windows PowerShell 5.1，不需要另外裝 PowerShell 7 |
| 權限 | 一般使用者 | 安裝以一般權限執行；只有偵測到 `CoworkVMService` 時，才會跳出一次系統管理員確認並安裝提權小幫手 |
| 工作排程器 | 用來註冊 `ClaudeGuard-*` 排程工作 | Windows 內建 |
| 編譯器 | Windows 內建的 `csc` | 安裝時用它編譯小幫手 `hiddenrun.exe` |
| Claude Code CLI | 需要時由安裝程式安裝，並引導登入 | RC 伺服器靠它執行 |
| Claude Desktop | 要守護 Desktop 時需要已安裝 | 設定檔的 `Desktop.Enabled` 可以關掉這一塊 |
| 雲端同步資料夾 | 選用：OneDrive 或 Dropbox | 手機下指令用；安裝時自動尋找，也可以用 `-SyncDir` 指定 |

## 安裝與移除

1. 下載 repo，雙擊 `Install-ClaudeGuard.cmd`。
2. 依序做完：複製檔案、編譯小幫手、寫設定、必要時安裝 Claude Code CLI 並登入、註冊排程、檢查並自動修復，最後在開始功能表放捷徑。安裝紀錄在 `%LOCALAPPDATA%\ClaudeGuard\logs\`。
3. 要移除就雙擊 `Uninstall-ClaudeGuard.cmd`。

## 安裝會動到什麼

- 檔案放在 `%LOCALAPPDATA%\ClaudeGuard`（設定、紀錄、備份），並註冊 `ClaudeGuard-*` 排程工作與開始功能表捷徑。
- **免核准模式（預設不開）**：你同意時，會在 `~/.claude/settings.json` 加一行 `skipDangerousModePermissionPrompt = true`，只動這一行，動之前先備份。開了之後 RC 會話執行動作不再逐項詢問，要不要開自己決定。
- **插電時不自動睡眠**：桌機預設會處理；筆電要加 `-DisableSleepOnAC` 才會改。
- **移除時**：先正常停止 RC 伺服器，移除排程工作、捷徑與提權小幫手，還原安裝時改過的睡眠設定；如果免核准設定是 ClaudeGuard 加的，會問你要不要還原。加 `-Purge` 才會連 `%LOCALAPPDATA%\ClaudeGuard` 一起刪。

## 已知限制

- **Windows 上的實跑驗證還沒做完。** 稽核是在沒有 Windows PowerShell 的環境做的；已驗證與還沒驗證的項目，以及 Windows 10／11 驗收清單，都寫在[稽核報告](docs/ClaudeGuard-v0.3-FULL-DEBUG.md)。
- 單元測試（`tests/guard.tests.ps1`）不需要 Windows，Windows 專屬的動作都換成假函式，只驗證判斷邏輯。
- RC 端對端檢查的目標會話類型與 Claude Code CLI 的行為，還需要在實機確認（稽核報告的 P3）。

## 文件

| 想知道 | 看這份 |
|---|---|
| 稽核結果、Windows 驗收清單 | [ClaudeGuard-v0.3-FULL-DEBUG.md](docs/ClaudeGuard-v0.3-FULL-DEBUG.md) |
| 設定檔範例 | [`guard.example.json`](guard.example.json) |
| 打包過的版本（v0.2、v0.3、v0.3-auditfix） | [`releases/`](releases) |
| v0.2 原始碼 | [`archive/v0.2/`](archive/v0.2) |
