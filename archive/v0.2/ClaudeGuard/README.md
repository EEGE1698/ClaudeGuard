# ClaudeGuard（v0.2）

守護 Windows 上的 Claude Desktop 與 Claude Code Remote Control（RC）。目標只有一個：**RC 一定要能用**，Desktop 更新卡住也要自己恢復。

日期：2026-10-14｜狀態：已實作。已在 Linux 通過語法、Windows PowerShell 5.1 相容性與 204 項單元測試，**尚未在 Windows 實機執行**（見第 6 節）。

---

## 0. 一分鐘看懂

- **RC 不再依附 Desktop。** 守護程式自己跑 `claude remote-control` 伺服器（Claude Code CLI 的伺服器模式），交給小程式 `hiddenrun.exe` 監督：程序一結束，5 秒內重啟。Desktop 更新、重啟都不會再把 RC 帶走。
- **Desktop 另外守護。** 先分辨真的在更新還是假訊號；更新期間不搶著啟動；逾時、卡住或沒更新到最新版，就依修復階梯 R1–R5 處理，直到恢復。
- **重開後一定驗證。** 檢查程序、對外連線、日誌、登入狀態，再對 RC 會話送一則測試訊息，確認它經由 RC 送進這台電腦的會話（端對端）。
- **啟動方式自動調整。** `claude remote-control` 若在背景（沒有終端機）一啟動就結束，會自動改用其他啟動方式，最後改用隱藏的真正主控台。
- **平常零常駐。** 沒有常駐的守護程序，全靠排程器喚醒。每分鐘啟動一次小程式看 inbox（約數十毫秒，沒有指令就不啟動 PowerShell），每 20 分鐘巡檢一次。RC 伺服器本身必須常駐。
- **遠端控制。** 在手機的雲端硬碟 App 建一個檔案或資料夾當指令（例如 `restart`），看 `status.txt` 了解狀態。
- **不需要手機核准。** RC 會話預設 `bypassPermissions`（見 4.7 的風險說明）。

---

## 1. 檔案

| 檔案 | 用途 |
|---|---|
| `install.ps1` | 安裝：編譯 hiddenrun、建立設定、檢查 CLI 與登入、註冊排程、RC 首次設定、建立捷徑 |
| `guard.ps1` | 主程式（巡檢、修復、RC 健康檢查、指令、狀態檔、診斷） |
| `hiddenrun.cs` | 輔助小程式原始碼；安裝時用 Windows 內建 `csc.exe` 編譯成 `hiddenrun.exe`（GUI 子系統，不閃視窗） |
| `elevated.ps1` | 提權小幫手：只能停／啟白名單服務（`CoworkVMService`），裝在 Program Files |
| `uninstall.ps1` | 移除（`-Purge` 連資料一起刪） |
| `guard.example.json` | 設定範例 |
| `tests/guard.tests.ps1` | 單元測試（不需要 Windows） |

安裝後的資料位置：

```
%LOCALAPPDATA%\ClaudeGuard\
  guard.ps1  hiddenrun.exe  guard.json
  state\state.json  state\projects.json      狀態、動態專案
  logs\guard.log  logs\status.txt  logs\hiddenrun.log  logs\diag-*.txt
  rc\<名稱>.spec .out.log .debug.log .run .stop .kick .pong
  cache\     下載的 Desktop 安裝檔
  backup\    深度修復前的快照
%ProgramFiles%\ClaudeGuard\   elevated.ps1、hiddenrun.exe（一般使用者不可改）
<同步資料夾>\<電腦名稱>\  inbox\  done\  status.txt
```

---

## 2. 安裝

需求：Windows 10/11（內建 Windows PowerShell 5.1 與 .NET Framework 4.x）、Claude Pro/Max 等支援 RC 的方案、手機上有同一個雲端硬碟（OneDrive、Dropbox 等）。

1. 把整個資料夾放到電腦上，開 PowerShell（不用系統管理員）：
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\install.ps1
   ```
   常用參數：
   ```powershell
   .\install.ps1 -SyncDir "$env:OneDrive\ClaudeGuard" -AcceptBypass -DisableSleepOnAC
   ```
2. 依提示操作：
   - 沒有 Claude Code CLI 時，可以直接用官方安裝程式安裝；沒登入就執行 `claude auth login`（必須是 claude.ai 帳號，API key 不能用 RC）。
   - 免核准模式要先接受一次風險確認，安裝程式會在 `~/.claude/settings.json` 寫入 `"skipDangerousModePermissionPrompt": true`（原檔先備份）。
   - 提權小幫手會跳出一次系統管理員確認。
   - **RC 首次設定**：每台 RC 伺服器會開一個新視窗。第一次要回答 `Enable Remote Control? (y/n)` 與 `Trust <資料夾>? [y/N]`，都回答 `y`。看到會話網址後按 Ctrl+C 關掉，守護程式會接手。
3. 完成後在 claude.ai/code 或手機 App 的會話清單，找名稱為「**電腦名稱 main**」、有綠點的會話。

> 重要：受保護的是這個「伺服器會話」，不是 Desktop 裡 Code 分頁開的會話。Desktop 內的會話仍會隨 Desktop 重啟而中斷。

---

## 3. 使用

### 3.1 手機下指令

在 `<同步資料夾>\<電腦名稱>\inbox\` 建立**檔案或資料夾**，名稱就是指令。多數雲端 App 建資料夾最方便。副檔名（.txt、.docx 等）會被忽略。約 1 分鐘加同步時間內執行；處理完移到 `done\`，結果寫在 `status.txt`。

| 指令 | 作用 |
|---|---|
| `status` | 立即更新狀態檔 |
| `probe` | 立即完整檢查，含 RC 端對端測試 |
| `restart` | 重啟 Desktop（等閒置）＋ 所有 RC 伺服器 |
| `restart-desktop` / `force` | 只重啟 Desktop；`force` 不等閒置 |
| `restart-rc` / `restart-rc-名稱` | 重啟全部或指定的 RC 伺服器 |
| `update` | 立即下載並安裝最新 Desktop |
| `cliupdate` | 更新 Claude Code CLI，RC 伺服器閒置時重啟套用 |
| `deep` / `deep-force` | 深度修復（`deep-force` 不受冷卻限制） |
| `pause` / `resume` | 暫停／恢復守護（暫停時 RC 伺服器維持現狀，仍由 hiddenrun 保活） |
| `desktop-off` / `desktop-on` | 關閉 Desktop 並保持關閉／恢復 |
| `rc-off-名稱` / `rc-on-名稱` | 停止並保持停止／恢復某台 RC 伺服器 |
| `newproj-名稱` | 在專案根目錄建新資料夾（並 `git init`），起一台專屬 RC 伺服器 |
| `stopproj-名稱` / `startproj-名稱` | 移除／啟動動態專案的伺服器（資料夾保留） |
| `diag` | 產生診斷報告（只留本機，不同步） |

也接受中文別名：重啟、暫停、恢復、狀態、測試、診斷、更新、強制重啟。要加一層保護可在 `guard.json` 設 `Remote.Token`，指令改成 `restart@你的token`。

### 3.2 本機

開始功能表的「ClaudeGuard」資料夾有以下捷徑：狀態、立即完整檢查、暫停／恢復守護、關閉 Claude 並保持關閉、開啟 Claude、RC 首次設定、診斷報告、移除。

> 手動關掉 Desktop 的建議做法：用「關閉 Claude 並保持關閉」。直接從系統匣結束的話，預設 20 分鐘內會被拉起，原因見 4.8。

---

## 4. 運作方式

### 4.1 排程與待機成本

| 排程工作 | 觸發 | 做什麼 |
|---|---|---|
| `ClaudeGuard-Patrol` | 每 20 分鐘 | 巡檢；一切正常約 1–3 秒結束，有異常就進修復迴圈 |
| `ClaudeGuard-Event` | 登入（+1 分）、解鎖、遠端／本機連線（+30 秒）、睡眠喚醒（+2 分） | 同巡檢，且會忽略「推斷為手動關閉」 |
| `ClaudeGuard-Crash` | 應用程式錯誤或無回應事件（1000/1002，claude.exe，+30 秒） | 當機時立即檢查，不等 20 分鐘 |
| `ClaudeGuard-Gate` | 每 1 分鐘 | `hiddenrun gate`：inbox 沒東西就立刻結束（約數十毫秒），不啟動 PowerShell |
| `ClaudeGuard-RC-名稱` | 登入（+30 秒） | `hiddenrun exec` 監督 RC 伺服器；無時間上限、失敗自動重啟 |
| `ClaudeGuard-Elevated` | 僅按需 | 最高權限執行 `elevated.ps1` |

- 所有工作都設為「使用者登入時執行」，插電與電池都會跑，錯過的排程在喚醒後補跑。
- 解鎖、喚醒觸發器若因權限無法建立，`ClaudeGuard-Event` 會退回只用登入觸發，安裝時會提示；喚醒後改由巡檢在 20 分鐘內接手。
- 全部用 `hiddenrun.exe`（GUI 子系統）啟動，不會閃出主控台視窗。
- 修復迴圈最多連續 110 分鐘；之後交給下一次巡檢接續，狀態都存在 `state.json`。

### 4.2 Desktop：分辨真更新與假訊號

1. **嫌疑**：只讀 `main.log` 新增的內容，比對 `UpdateSuspectRegex`（預設含 `beforeQuitForUpdate`、`going down for update` 等），並從同一行抓目標版號（例如 `2.37338.0`，會排除 Chrome、Electron 的版號）。
2. **判定**：
   - 程式仍在執行、版本沒變：判定為**假訊號**，只記錄。
   - 程式因更新而關閉：進入「等待更新」，期間**不搶著啟動**。等待 20 分鐘；若偵測到更新程式仍在執行，最多延長到 45 分鐘。
   - 等待逾時仍沒回來：**R3**（清殘留程序、停 `CoworkVMService`、重新啟動）。這正是你遇到的「關了、沒更新上、也不重啟」。
3. **驗證最新版**：最新版本從官方下載轉址讀出。例如 `claude.ai/api/desktop/win32/x64/setup/latest/redirect` 會轉到 `…/releases/win32/x64/2.37337.1/ClaudeSetup-….exe`，版號就在網址裡。更新後回來的版本若仍低於最新，**不等 20 分鐘，直接 R4**。
4. **其他判斷**：
   - 已安裝新版但執行中仍是舊版：R2，重啟以套用。
   - 一直落後最新版超過 12 小時（內建更新沒動作）：閒置時 R4。

### 4.3 Desktop 修復階梯

| 步驟 | 動作 | 何時 |
|---|---|---|
| R1 | 啟動 | 沒在執行、沒有更新跡象 |
| R2 | 優雅關閉（等閒置）→ 啟動 | 無回應超過 120 秒、要套用已安裝的更新、R1 沒成功 |
| R3 | 關閉（不等閒置）→ 清殘留程序 → 停服務 → 啟動 | 更新卡住、R2 沒成功 |
| R4 | R3 ＋ 下載最新安裝檔（驗 Anthropic 數位簽章）→ 安裝 → 啟動 | 版本不是最新、R3 沒成功 |
| R5 | 深度修復（4.5） | R4 沒成功 |

- 每一步之後等啟動（預設 90 秒），再確認「程式在、有回應、穩定 30 秒、版本符合期望」。沒通過就升一級；R5 之後回到 R1 繼續，無條件直到恢復。只有 `pause` 能中止。
- **安全閥**：
  - 破壞性步驟之間至少間隔 3 分鐘；冷卻中先排隊，期間若程式自行恢復就取消。
  - R4 間隔至少 30 分鐘、R5 至少 60 分鐘，冷卻中自動降級。
  - 偵測不到 Desktop 安裝時只回報，不升級，避免誤停服務或誤重裝。
- 啟動一律透過 `explorer.exe`（MSIX 用 `shell:AppsFolder\<AUMID>`），Desktop 以一般權限執行，也不會成為守護程式的子程序。

### 4.4 優雅關閉（先請它自己收尾）

1. **閒置閘**：等 CPU 低於 5%，且 `~/.claude/projects` 的對話檔 60 秒沒有更新。最多等 10 分鐘，逾時照樣繼續。這些等待只是讓手上的工作有時間收尾。
2. **Restart Manager**：送出與安裝程式更新時相同的「請關閉以便更新」請求（`WM_QUERYENDSESSION`／`ENDSESSION_CLOSEAPP`），讓程式自行保存後結束。這就是你要的「假關機訊號」，而且是 Windows 正式的機制。
3. 一般關窗（WM_CLOSE）。
4. 直接對視窗送關機訊息。
5. `taskkill`（不強制）。
6. 最後才強制結束，必要時由提權小幫手停 `CoworkVMService`（直接殺它會被自動拉起）。

RC 伺服器則是送 **Ctrl+C**：伺服器正常結束、會話不封存，同一資料夾重啟後就接回原會話（官方：約 4 小時內）。

### 4.5 深度修復（狀態不明、更新卡一半）

1. **磁碟檢查**：剩餘空間不足 5 GB 時只輸出診斷報告，不動任何東西。
2. **停穩**：關閉 Desktop、清殘留程序、停服務。
3. **快照**：同一事件只做一次，之後的重試都對照同一個原狀態。
   - 用 `robocopy` 備份 Desktop 資料（`%APPDATA%\Claude`，以及 MSIX 版的套件資料夾）。
   - 排除快取；單一子資料夾超過 500 MB 就略過並記錄。
   - 寫入 `facts.json`（安裝、版本、服務、待重開機旗標）。快照資料夾的權限只開給你與 SYSTEM。
4. **清環境**：Electron 快取一律**移入隔離區**，不直接刪，可還原。`ResetAppData=true` 才會整個移走 app 資料（等於登出）。
5. **修套件**：MSIX 套件狀態異常時重新註冊。
6. **套用更新**：下載最新安裝檔，驗證簽章後安裝。
7. **收尾**：啟動並回到驗證流程；保留最近 3 份快照。

Claude Code 的對話（`~/.claude`）不會被動到，所以不在快照範圍內。

### 4.6 RC：伺服器、監督與健康檢查

**伺服器**：`claude remote-control --name "<電腦名稱> <名稱>" --permission-mode bypassPermissions --debug-file … --verbose`，工作目錄是設定的資料夾（預設 `%USERPROFILE%\ClaudeProjects`，不可用使用者主目錄，因為主目錄的信任設定不會被儲存）。

**監督（`hiddenrun exec`）**：
- 以隱藏方式啟動。啟動方式有三種，`Rc.LaunchMode` 預設 `auto` 依序嘗試：

  | 方式 | 做法 | 何時用 |
  |---|---|---|
  | `pipe` | stdin 立刻關閉（等同 /dev/null），輸出導向檔案 | 預設。互動提問不會卡住，會直接報錯，再由守護程式辨識 |
  | `pipe-keep` | stdin 保持開啟、不寫入 | CLI 一讀到 stdin 結束就退出時 |
  | `console` | `conhost --headless`：真正的主控台、沒有視窗 | CLI 需要終端機時。輸出不收集，會話網址與錯誤改從 debug log 讀 |

  子程序連續 3 次在 60 秒內結束、又沒有可辨識的錯誤（未信任、未登入等）、網路正常時，換下一種並立即重試；`status.txt` 會顯示目前的啟動方式。官方文件提到非終端機時信任提問會直接報錯，代表背景執行是預期的用法，所以 `pipe` 應該可行；其餘兩種是保險。
- stdout/stderr 寫到 `rc\<名稱>.out.log`，去除顏色碼，超過 5 MB 輪替。監督程式每次啟動子程序都寫入 `=== [start]` 標記，錯誤只看最後一次啟動之後的輸出。
- 啟動前清掉會讓 RC 失效的環境變數（`ANTHROPIC_API_KEY`、`ANTHROPIC_BASE_URL`、`DISABLE_GROWTHBOOK` 等）。
- 子程序結束就依 5／15／60／300 秒退避重啟；穩定執行 10 分鐘後退避歸零。
- 子程序放在「監督程式結束就一併結束」的工作物件中，避免同一資料夾殘留兩個伺服器，破壞會話續接。
- 狀態寫在 `rc\<名稱>.run`。`.stop` 檔表示優雅停止並結束監督，`.kick` 檔表示跳過退避立即重啟。

**健康檢查（每次巡檢）**：

| 檢查 | 判定 | 結果 |
|---|---|---|
| 監督程式 | 沒在跑 | 啟動排程工作 |
| 子程序 | 在退避中 | 等待；若輸出含「需要你處理」的錯誤（未信任、未登入、未同意 RC、參數不支援等），標 `NEEDS-USER`，不讓修復迴圈空轉 |
| P2 連線 | 程序樹沒有任何已建立的對外連線（任何連接埠，排除本機；走 Proxy 也算），且在 5 分鐘視窗內連續觀察滿 90 秒 | 硬重啟 |
| P3 日誌 | 出現 `DeadRegex`（重連已放棄等）。剛換新子程序的那一輪不看，因為多半是上一個子程序留下的 | 硬重啟 |
| P3 日誌 | debug log 30 分鐘沒有任何寫入。只在這個子程序啟動後寫過 debug log 時才判斷，否則只在狀態檔註明 | 軟重啟 |
| 登入 | 每 60 分鐘 `claude auth status`（不耗用量）；不是 claude.ai 登入 | 標 `NEEDS-USER` |
| CLI 版本 | 磁碟上的 CLI 比執行中的新（自動更新已下載） | 軟重啟 |
| 設定 | `guard.json` 改了 | 軟重啟 |
| 端對端 | 見 4.6.1；連續兩次失敗 | 硬重啟 |

- **硬重啟**立刻執行。**軟重啟**等到會話閒置（對話檔 2 分鐘沒有更新）才做，最多等 30 分鐘。
- 每台伺服器一小時最多自動重啟 6 次，超過就只回報，直到下一個小時；用指令觸發的重啟不受限。
- RC 回報需要更新 CLI 時（例如「unexpected server response」），會自動 `claude update` 再重啟。
- 官方記錄伺服器端約每 25 分鐘切一次連線並自動重連，這是正常現象，不算故障，所以單次快照看不到連線也不會重啟。

#### 4.6.1 端對端測試（送測試訊號、等回覆）

- **方式**：`claude -p "<測試訊息>" --cloud <會話 ID>` 會把訊息排進會話（官方文件：送出後立即結束，成功時回傳 `{ok, session_id, url}`）。訊息經 Anthropic 伺服器，從 RC 連線送到你電腦上的會話。測試訊息帶一段隨機碼，兩種證據：
  - **送達**（通過條件）：隨機碼出現在本機 `~/.claude/projects/<這個資料夾>` 的對話紀錄裡，代表訊息已經由 RC 送進這台電腦的會話。只看伺服器資料夾（含其 worktree）在送出後有更新的紀錄檔。
  - **回覆**（更強）：會話把隨機碼寫進 `rc\<名稱>.pong`，代表會話也執行了工具。免核准模式下通常都會有；其他模式寫檔可能需要核准，所以不列為必要條件。
- 送訊息的 CLI 在 `ClaudeGuard\probe` 資料夾執行，不會混進伺服器的對話紀錄。
- **時機**：每次（重）啟動後、每 6 小時一次（僅在閒置時）、收到 `probe` 指令時。
- **會話 ID**：從伺服器輸出的網址 `https://claude.ai/code/session_…` 讀取，也可在設定中指定。
- **未驗證**：官方文件只說明 `--cloud <id>` 適用於雲端會話，**沒有說 RC 會話是否支援**。若回報不支援，自動停用 24 小時，改以 P1–P3 判斷，狀態檔會註明。
- **副作用**：測試訊息與回覆會出現在該會話的對話紀錄裡，每次消耗一點用量。不想要的話，把 `Rc.E2E.Enabled` 設為 false，或把 `EveryMin` 設為 0，只在重啟後與 `probe` 時測。

### 4.7 免核准模式（bypassPermissions）

- RC 伺服器以 `--permission-mode bypassPermissions` 啟動，會話中的指令與檔案修改都不會再詢問。只有官方列為「任何模式都會詢問」的少數動作例外，例如明確的 ask 規則、刪除關鍵路徑。
- 前提是 `~/.claude/settings.json` 有 `"skipDangerousModePermissionPrompt": true`；伺服器沒有終端機，無法自己回答那個確認。
- **風險**：任何能操作你 claude.ai 帳號的人，都等同取得這台電腦的完整執行權。官方建議只在隔離環境使用此模式。要折衷可改 `auto`：由背景分類器把關，但被擋太多次時仍會停下來等人確認。

### 4.8 保活與「手動關閉」

- **Desktop**：沒在執行就拉起，除非是以下情況：
  - `pause`：守護全部暫停，重開機後仍有效。
  - `desktop-off`：只關 Desktop。
  - 推斷為手動關閉：預設關閉，因為還不知道你的 `main.log` 正常退出時寫什麼。校準後設定 `CleanQuitRegex` 與 `InferManualQuit=true` 才會啟用；之後下次登入或開機仍會拉起。
- **RC**：由監督程式 24 小時保活。只有 `rc-off-名稱` 或 `pause` 期間的手動操作能讓它停。
- **登出、重開機、睡眠**：
  - 登出後所有使用者工作都會停，登入時自動恢復。要「開機後不用人登入也恢復」，需要設定自動登入（建議搭配 BitLocker 與自動鎖定）。
  - 電腦睡著時 RC 一定離線。插電時建議不睡眠（安裝參數 `-DisableSleepOnAC`）。
  - 喚醒後 2 分鐘會檢查一次。

### 4.9 遠端開新專案、多台 RC 監控

- `newproj-名稱` 會在專案根目錄建資料夾，寫入 `state\projects.json`，註冊並啟動一台專屬伺服器，會話名稱「電腦名稱 名稱」。名稱只能用小寫英數、`-`、`_`，最多 40 字；預設最多 5 個專案。
- **工作區信任**：伺服器在非終端機下遇到未信任的資料夾會直接報錯，此時狀態檔會顯示 `NEEDS-USER`。新資料夾是否沿用上層資料夾的信任，**尚未驗證**。不沿用的話，請到開始功能表執行「RC 首次設定」。替代做法是不開新伺服器：在 main（位於專案根目錄）的會話裡請 Claude 到子資料夾工作。
- **監控**：
  - 每台伺服器各自檢查，`status.txt` 逐台列出狀態、會話網址、連線數、日誌新鮮度、端對端結果。
  - 多台電腦各自寫在 `<同步資料夾>\<電腦名稱>\status.txt`。檔案超過 45 分鐘沒更新，表示那台電腦的守護沒在跑（關機、睡眠或登出）。
  - 每台伺服器都是常駐程序，數量越多越吃記憶體。

---

## 5. 設定（`guard.json`）

只需要寫想改的欄位，其他用預設值。完整範例見 `guard.example.json`。

| 欄位 | 預設 | 說明 |
|---|---|---|
| `SyncDir` | 安裝時詢問 | 同步資料夾中的 ClaudeGuard 目錄；會自動加電腦名稱子資料夾 |
| `DryRun` | false | 只記錄不動作 |
| `Remote.Token` | 空 | 指令需附 `@token` |
| `Desktop.Enabled` | true | 是否守護 Desktop |
| `Desktop.UpdateSuspectRegex` | 見範例 | 更新跡象（**校準**） |
| `Desktop.CleanQuitRegex` / `InferManualQuit` | 空 / false | 手動關閉推斷（**校準**後才開） |
| `Desktop.UpdateGraceMin` / `UpdateMaxWaitMin` | 20 / 45 | 等更新完成的時間 |
| `Desktop.OutdatedGraceHours` | 12 | 落後最新版多久才主動更新 |
| `Desktop.InstallerArgs` | [] | Desktop 安裝檔的靜默參數（**校準**） |
| `Desktop.UseWinget` | false | 改用 `winget upgrade Anthropic.Claude` |
| `Desktop.UseRestartManager` | true | 優雅關閉時送 Restart Manager 關閉請求 |
| `Desktop.MaxIdleWaitMin` | 10 | 等閒置的上限 |
| `DeepRepair.Armed` | true | false 時深度修復只做快照與診斷 |
| `DeepRepair.ResetAppData` | false | 深度修復時是否整個重設 app 資料（會登出） |
| `Rc.ProjectsRoot` | `%USERPROFILE%\ClaudeProjects` | 專案根目錄 |
| `Rc.Servers` | `[{ "Name": "main" }]` | 固定的伺服器；可設 `Dir`、`Title`、`PermissionMode`、`Spawn`（`same-dir`/`worktree`/`session`）、`Capacity`、`ExtraArgs`、`Enabled` |
| `Rc.DefaultPermissionMode` | `bypassPermissions` | 權限模式 |
| `Rc.ExtraArgs` | `["--verbose"]` | 額外伺服器參數 |
| `Rc.LaunchMode` | `auto` | 啟動方式：`auto`（自動切換）、`pipe`、`pipe-keep`、`console`（見 4.6）。`Servers` 項目也可個別設定 `LaunchMode` |
| `Rc.QuickExitSec` / `QuickExitsToSwitch` | 60 / 3 | 幾秒內結束算「立即結束」、連續幾次就換啟動方式 |
| `Rc.DeadRegex` / `OkRegex` | 見範例 / 空 | 日誌判定（**校準**） |
| `Rc.StaleMin` | 30 | 日誌多久沒動靜算異常 |
| `Rc.MaxRestartsPerHour` | 6 | 自動重啟上限 |
| `Rc.E2E.Enabled` / `EveryMin` / `WaitSec` / `SessionId` | true / 360 / 240 / 空 | 端對端測試 |
| `Rc.MaxProjects` | 5 | `newproj` 上限 |

改完不用重裝；下次巡檢生效，RC 伺服器會在閒置時自動重啟套用。

---

## 6. 驗證狀態

**已驗證（Linux 容器）**
- 四支 PowerShell 腳本語法解析通過。PSScriptAnalyzer 以 Windows PowerShell 5.1 設定檔檢查語法、指令、型別相容性：0 項問題。
- 204 項單元測試全部通過，涵蓋：
  - 引號與參數傳遞
  - 版本比較與下載網址解析
  - log 增量讀取、輪替、換檔
  - 更新訊號與假訊號
  - Desktop 修復階梯（更新等待、逾時、驗證、升級、冷卻、自行恢復、無回應、落後、手動關閉、偵測不到安裝）
  - RC 健康判定（各種失敗、端對端、軟／硬重啟、舊子程序的錯誤與日誌不誤判、debug log 沒寫入時不重啟）
  - RC 啟動方式自動切換（含已知錯誤不切換、固定設定不切換）
  - 端對端送達判定（對話紀錄比對、worktree、舊紀錄與其他資料夾不算、會話不存在、不支援）
  - 對外連線判定（本機迴路位址排除）
  - inbox 指令與 token、新增／移除專案、狀態檔
- 編碼：繁中 Windows 的 Windows PowerShell 5.1 會用 Big5 讀取沒有 BOM 的腳本，模擬結果 `guard.ps1`、`install.ps1` 會解析失敗。所以所有 `.ps1` 與 `hiddenrun.cs` 都存成 UTF-8（含 BOM），編譯時另加 `/codepage:65001`。
- `hiddenrun.cs` 以 C# 5 編譯無警告，自我測試通過。在 mono 實測：
  - 監督模式：退避重啟、kick、停止、環境變數清除、去顏色碼。
  - stdin：`close` 時子程序立刻讀到 EOF，`keep` 時一直等待、不會收到 EOF。
  - 閘門模式：只有系統檔時不啟動、有指令才執行。
- 用真實程式碼路徑（不替換函式）跑過巡檢與狀態模式，沒有例外。

**未驗證（需要在你的 Windows 上跑）**
- 排程工作註冊：特別是事件觸發器與解鎖觸發器的 CIM 建立方式，以及非系統管理員能否建立事件觸發工作。
- `hiddenrun` 的 Windows API：Ctrl+C 附加主控台（含主控台模式下改附加到子程序）、工作物件、Restart Manager、視窗訊息、`conhost --headless`。
- MSIX／Squirrel 安裝偵測、主程序辨識、`main.log` 實際位置與更新字串。
- `claude remote-control` 用哪一種啟動方式能常駐（自動切換會處理，但要看 `status.txt` 確認）；會話網址是否印在輸出或 debug log 中。
- `claude -p … --cloud <id>` 能否送進 RC 會話（4.6.1）。
- Desktop 安裝檔（`ClaudeSetup-*.exe`）是否需要靜默參數、是否會跳出畫面。
- 實際記憶體用量。

---

## 7. 第一天校準清單

1. 安裝完開 `status.txt`：`[RC main]` 應為 `UP`，並有會話網址、`端對端：OK`。若顯示 `NEEDS-USER`，照提示處理。同一行的「啟動方式」若已自動換成 `pipe-keep` 或 `console`，代表預設方式在你的 CLI 版本不相容，可在 `guard.json` 把 `Rc.LaunchMode` 固定成那個值。
2. 手機打開會話清單，確認「電腦名稱 main」有綠點，能對話、能執行指令。
3. 在 inbox 建一個 `probe` 資料夾，約 1–2 分鐘後看 `status.txt` 是否更新。
4. 等下一次 Desktop 更新（或用 `update` 指令觸發），之後看 `logs\guard.log`：
   - 有沒有「Desktop log 出現更新訊息」？沒有的話，到 `%APPDATA%\Claude\logs\main.log` 找更新當下的字串，加進 `UpdateSuspectRegex`。
   - R4 的安裝程式有沒有逾時？有的話設定 `InstallerArgs`。
5. 若端對端顯示「不支援」，代表 `--cloud` 不能送進 RC 會話，維持 P1–P3 即可。
6. 想要「手動關閉就不拉起」：正常關一次 Desktop，看 `main.log` 尾端的退出字串，填入 `CleanQuitRegex`，再設 `InferManualQuit: true`。
7. 用工作管理員看 `hiddenrun.exe`、`claude.exe`、巡檢時 `powershell.exe` 的記憶體。
8. 有任何異常：開始功能表「ClaudeGuard 診斷報告」，把 `logs\diag-*.txt` 給我。

---

## 8. 風險與限制

- **免核准模式**等於把電腦交給帳號持有者（4.7）。同步資料夾帳號被盜的話，對方可以重啟、暫停或開新專案，但無法傳入任意指令。
- **提權小幫手**：使用者層級的程式也能觸發它，所以它只能停／啟白名單服務，腳本放在一般使用者無法修改的 Program Files，並拒絕符號連結與過期請求。
- `hiddenrun.exe` 是在你電腦上即時編譯、沒有數位簽章的程式，少數防毒軟體可能會提示。原始碼就是 `hiddenrun.cs`。
- 同一個資料夾**不要再手動開一台** `claude remote-control`，會破壞會話續接。
- RC 停擺超過約 4 小時，重啟後會是新會話，網址會變；狀態檔會顯示新網址。
- Desktop 內 Code 分頁的 RC 會話不在保護範圍內（2 節）。
- 無法保證每次都能證明「最新版」：查不到下載轉址時（例如離線），沿用上次查到的版本。
- 修復迴圈每次最多 110 分鐘，之後由 20 分鐘後的巡檢接續，中間有空檔；RC 伺服器的保活不受影響。
- `console` 啟動方式收不到伺服器的畫面輸出；若伺服器卡在互動提問，只能從「啟動後沒有任何動靜」推斷，狀態檔會提示執行「RC 首次設定」。

---

## 9. 移除

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\ClaudeGuard\uninstall.ps1"          # 保留資料
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\ClaudeGuard\uninstall.ps1" -Purge   # 全部刪除
```

移除時會先優雅停止 RC 伺服器。`settings.json` 裡的 `skipDangerousModePermissionPrompt` 不會被移除，需要時請手動刪。

---

## 10. 下一版可以考慮

- **未登入也跑 RC**：RC 工作改用 S4U（不需登入）。需先驗證 Claude Code 的憑證存放方式在 S4U 下能否讀取。
- **故障推播**：目前只寫狀態檔（設定已預留 `notify_cmd`）。
- **零輪詢閘門**：用 NTFS 稽核事件觸發，取代每分鐘一次。
- **更快的 Desktop 停止偵測**：訂閱 AppX 部署事件（AppXDeploymentServer），更新一開始就觸發。
- **端對端專用會話**：避免測試訊息出現在工作會話裡。
- **信任繼承**：若驗證上層資料夾的信任不會被新資料夾沿用，`newproj` 可在建立後自動開首次設定視窗。

---

## 11. 來源

- Remote Control：https://code.claude.com/docs/en/remote-control
- CLI 指令與旗標（`claude auth status`、`claude update`、`--cloud`、`--debug-file`）：https://code.claude.com/docs/en/cli-reference
- 雲端會話與 `--cloud <id>` 送訊息：https://code.claude.com/docs/en/claude-code-on-the-web
- 權限模式與 `skipDangerousModePermissionPrompt`：https://code.claude.com/docs/en/permission-modes
- 安裝與自動更新（Windows 路徑）：https://code.claude.com/docs/en/setup
- 跨會話訊息：https://code.claude.com/docs/en/cross-session-messaging
- Desktop（下載網址、RC 設定、Dispatch）：https://code.claude.com/docs/en/desktop
- Projects「Work locally」：https://code.claude.com/docs/en/claude-projects
- Desktop Store 版更新卡住、`CoworkVMService`：https://github.com/anthropics/claude-code/issues/46179
- RC 約每 25 分鐘重連：https://claudeissues.com/issue/34868-remote-control-websocket-disconnects-every-25-minutes-due-to-server-side-connect
- RC 重連耗盡（1002）：https://claudeissues.com/issue/31853-remote-control-websocket-disconnects-every-25-min-permanently-dies-after-3rd-rec

## 版本紀錄

- v0.2（2026-10-14）：首個實作版。自管 RC 伺服器與監督、啟動方式自動切換、端對端測試（以送達本機會話為準）、Desktop 更新判定與 R1–R5、Restart Manager 優雅關閉、深度修復、inbox 指令、動態專案、免核准模式。腳本以 UTF-8（含 BOM）存檔，避免繁中 Windows 解析失敗。
- v0.1（2026-10-14）：設計稿。
