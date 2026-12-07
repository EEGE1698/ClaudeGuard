# ClaudeGuard v0.3 — FULL DEBUG 稽核報告

稽核日期：2026-10-15  
對象：`ClaudeGuard-v0.3.zip`  
方式：ZIP 完整性、JSON 解析、原始碼靜態檢視、測試涵蓋檢視；本執行環境沒有 Windows PowerShell、PowerShell 7、.NET/C# 編譯器，因此不能宣稱 Windows 執行測試已通過。

## 結論

已完成兩項可定位的修正：

1. **P1 — 移除包裝器錯誤回傳成功碼（已修）**：`Uninstall-ClaudeGuard.cmd` 原本無論 `uninstall.ps1` 成功或失敗都執行 `exit /b 0`，呼叫端會誤判成功。現在仍保持最後指令只有一個實體行（避免 `-Purge` 刪除執行中的檔案後，CMD 再讀取下一行），但依 PowerShell 的結束碼回傳 0 或 1。
2. **P2 — DEBUG 分享包可能洩漏登入帳號（已修）**：`Get-DebugEnvText` 收集 `quser.exe` 的登入工作階段，原遮蔽器只會遮使用者路徑中的帳號，沒有遮獨立的 `alice` 或 `DOMAIN\alice`。現在 Share 層級也會將邊界完整的帳號名稱遮成 `<user>`；Sync 層級仍保留帳號名。新增三項測試案例。

除以上兩項外，尚有下列需要留意的風險及 Windows 驗證項目。它們不能僅憑靜態閱讀就判定為已發生故障，故明確標成「需驗證／加固建議」，沒有冒險套用未經平台測試的大範圍變更。

## 發現明細

### [已修] P1 — Uninstall wrapper 隱藏失敗狀態

- 檔案：`Uninstall-ClaudeGuard.cmd` 最後一行。
- 根因：PowerShell 執行後不檢查 `%ERRORLEVEL%`／`errorlevel`，固定 `exit /b 0`。
- 影響：自動化腳本、捷徑或使用者看到結束碼會以為移除成功，即使 `uninstall.ps1` 回傳失敗（例如非互動環境未加 `-Yes`）。
- 修正：保留單行自刪行為；`if errorlevel 1` 回傳 1，否則回傳 0。單元測試同步改成檢查新契約。
- 限制：Windows CMD 的行為仍須在 Windows 10/11 上實跑確認；本環境沒有 `cmd.exe`。

### [已修] P2 — DEBUG 除錯包之登入使用者名稱遮蔽不完整

- 檔案：`guard.ps1` 的 `Protect-Text` 與 `tests/guard.tests.ps1` 的遮蔽測試。
- 根因：`Protect-Text -Level Share` 原本只把 `C:\Users\alice\...` 這類路徑遮成 `<user>`，但 DEBUG 環境報告會將 `quser.exe` 的文字輸出逐行加入除錯包，登入名稱若單獨出現便保留原值。
- 影響：分享除錯 ZIP 時可能暴露 Windows 帳號名稱，與包內 README 宣稱的使用者名稱遮蔽不一致。
- 修正：Share 模式新增完整 token 邊界比對；同步新增純帳號、`DOMAIN\username` 與 Sync 保留行為的測試。
- 限制：此修正以目前登入的 `$env:USERNAME` 為基準；若診斷文字中出現其他使用者名稱，仍不代表能辨識並全面遮蔽所有人名。

### [需加固／實機驗證] P2 — `.cmd`／`.bat` 呼叫的 shell 特殊字元邊界

- 檔案：`guard.ps1` 的 `Invoke-Exe`、`hiddenrun.cs` 的 `MakePsi`。
- 觀察：當 CLI 路徑副檔名是 `.cmd`／`.bat` 時，會經 `cmd.exe /c`；`ConvertTo-QuotedArg` 只在有空白、Tab、換行或雙引號時加引號，沒有因 `&`、`|`、`<`、`>`、括號等 CMD 元字元而加引號。含特殊字元但沒有空白的自訂安裝路徑，可能被 CMD 解讀成控制符號。
- 風險範圍：依 CLI 實際路徑／參數而定；預設常見路徑未必觸發。這是需加固的命令列轉義問題，並非已重現的遠端任意命令執行漏洞。
- 建議：在 Windows 對 `claude.cmd` 位於含 `&`／括號等字元路徑、額外參數含元字元、引號與百分號等案例建立整合測試，再統一修正 CMD escaping。不要只將所有字串加上雙引號就宣稱百分號展開等問題都已解決。

### [需驗證] P2 — `Invoke-Helper` 逾時後可能留下輔助程序

- 檔案：`guard.ps1` 的 `Invoke-Helper`。
- 觀察：等待逾時時直接回傳 `124`，沒有在該函式中終止或回收已啟動的 helper。
- 影響：若呼叫中的 helper 不理會逾時情境，可能短暫或持續留存；是否會發生取決於所呼叫的 hiddenrun 模式與其 timeout／stop 協定。
- 建議：在 Windows 建立故意卡住的 helper 測試，確認逾時後子程序、子孫程序及工作物件均被回收。若決定要殺程序，須限定到本次啟動之 PID／子樹，避免誤殺其他守護程序。

### [需驗證] P3 — Remote Control 端對端 probe 的目標會話類型與 CLI 行為

- 檔案：`guard.ps1` 的端對端測試，使用 `claude -p ... --cloud <id>`。
- 最新官方文件已確認 `claude -p "your message" --cloud <session-id> --output-format json` 是有效的「傳送後續訊息」方式，JSON 成功／失敗也使用 `{ok, session_id, url}`／`{ok: false, session_id, error}` 形狀；但文件同時明確區分 cloud sessions（在雲端執行）與 Remote Control（在本機執行）。因此文件不能單獨證明 `--cloud` 一定能把訊息送進本機 Remote Control 伺服器管理的 session。
- 程式已有 `not a cloud session`／`unknown option` 等結果轉成「不支援」並退回 P1–P3 健康判斷的處理；目前把它列為「端對端驗證能力受限」而不是確定會令 RC 失效的程式錯誤。
- 官方參考： [CLI reference](https://code.claude.com/docs/en/cli-reference)、[Send follow-ups from the CLI](https://code.claude.com/docs/en/claude-code-on-the-web#send-follow-ups-from-the-cli)、[Remote Control vs cloud sessions](https://code.claude.com/docs/en/remote-control#remote-control-vs-cloud-sessions)（查閱日期 2026-10-15）。
- 建議：在最新版 Windows CLI、實際訂閱與本機 RC session 上驗證訊息是否出現在該 session transcript；保留程式對「不支援」的溫和降級，不要將單一 probe 失敗直接等同伺服器故障。

## 靜態檢查結果

- 原始 ZIP：`unzip -t` 完整性檢查通過。
- `guard.example.json`：JSON 解析通過。
- 主要範圍已檢視：安裝／移除入口、PowerShell 執行包裝器、文字遮蔽及除錯包打包流程、程序呼叫與逾時處理、現有測試的相關斷言、README 對驗證狀態與風險的揭露。
- **沒有在本環境執行** `tests/guard.tests.ps1`，也沒有重新確認 README 所述的 754 個斷言、PSScriptAnalyzer、C# 編譯或 Windows API 測試。環境缺少執行所需的 PowerShell／Windows 執行時；這些不能寫成「本次已通過」。
- 此次補上 3 個遮蔽測試案例並調整 1 個 wrapper 契約測試。README 所述 754 項是原本基線；若該數字是斷言總數，修補版預期增加至 757 項，但本環境無法執行 PowerShell 測試，因此不宣稱 757 項通過。

## Windows 10/11 驗收清單（建議依序執行）

1. 以一般使用者執行 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\guard.tests.ps1`，確認整套測試與新增遮蔽測試通過。
2. 在測試副本中讓 `uninstall.ps1` 以非互動方式回傳非零（例如非互動執行且不傳 `-Yes`），確認 `.cmd` 結束碼是 1；正常取消或成功移除則依腳本既定契約為 0。
3. 以測試帳號名稱檢查 `Protect-Text 'quser alice 1 Active'` 與 `Protect-Text 'DOMAIN\alice 1 Active'`，確認 Share 模式不含原帳號，Sync 模式則依預期保留。
4. 在測試 VM 驗證 `.cmd` CLI 的特殊路徑／特殊字元、hiddenrun 各種逾時和停止情境。
5. 實際安裝前先備份現有 `guard.json`、`~/.claude/settings.json` 及工作資料；首次安裝不要開啟免核准模式。
6. 安裝後確認 `status.txt`、`check.txt` 中 RC server、登入、排程及 E2E probe 的結果；重開機、睡眠／喚醒、Desktop 更新、CLI 更新、雲端同步暫停／磁碟空間不足、移除及 `-Purge` 都要做一次回歸。

## 修補內容

- `guard.ps1`：Share DEBUG 遮蔽完整帳號名稱。
- `Uninstall-ClaudeGuard.cmd`：依 PowerShell 結束碼回傳 0／1，同時維持單行最後命令。
- `tests/guard.tests.ps1`：新增 3 個 username masking assertions，更新 uninstaller wrapper assertions。
- `README.md`：標明原版 754 項驗證是歷史紀錄，不代表本修補版已重新測試；補上預期斷言數與未重跑聲明。

此包是靜態稽核修正版，不是宣稱已在實機驗證的正式發布版。請先於測試環境跑上述驗收，再決定是否取代現有安裝。
