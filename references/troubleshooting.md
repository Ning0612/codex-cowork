# codex 疑難排解

審查與實作兩個模式共用。照症狀找條目；條目由踩過的實例寫成，新的坑加在對應平台最後面，
格式：症狀 → 根因 → 正確方式（可貼上執行）→ 已驗證於哪裡。

## 兩平台都會遇到

### codex hook 的三條操作契約——每條用錯都是靜默放行（2026-09-10 實測）
- **hook 需要 trust，否則在 `codex exec` 下被靜默略過**，連 `hook:` 字樣都不會出現。
  `owner` 欄位、`config.toml` 的 `trust_level`、`codex doctor` 都不是 trust 的來源。
  trust **由使用者在 codex 互動介面裡逐一核可**，核可後 `/hooks` 顯示 `Installed`／`Active`，
  狀態寫在 `config.toml` 的 `[hooks.state.'<hooks.json 路徑>:<event>:<entry>:<hook>']`。
  - **hook 內容一改，trust 就靜默失效**，要回 codex 重新核可。`install_codex_path_gate.py --probe`
    驗得到項目在不在、有沒有被停用，驗不了 `trusted_hash` 是否仍相符。
  - 拋棄式 `CODEX_HOME`（e2e 測試的隔離目錄）建不了 trust，那裡才用
    `--dangerously-bypass-hook-trust`（`test_codex_path_gate_e2e.sh`）；正式路徑不得帶這個旗標。
  - 程序細節與沿革：`../maintenance/environment.md`「怎麼讓閘門受信任」
- **PreToolUse 的 deny envelope 與 PermissionRequest 不同，用錯會 fail-open**：
  PreToolUse 要 `{"hookSpecificOutput":{"hookEventName":"PreToolUse",
  "permissionDecision":"deny","permissionDecisionReason":"…"}}`；
  寫成 `{"decision":{"behavior":"deny"}}` 會顯示 `hook: PreToolUse Failed` 然後放行。
- **驗證閘門有效只看 `Blocked`**：`hook: PreToolUse Blocked`／`PermissionRequest Blocked`。
  看到 `hook: xxx` 不算——`Failed` 也會印 `hook:`，而那是放行。
- **`--sandbox read-only` 只管 shell commands，不管內建讀檔工具**。主通道 `Bash` 攔得到，
  但 `view_image`（帶 `path`）與 `list_mcp_resources` 攔不到；已由
  `scripts/codex_path_gate.py` 的白名單處理，**那不是安全邊界**（Bash 通道不管、
  hook fail-open、閘門住在可寫目錄裡）。
- payload 結構、四輪演進史、「防護措施本身會創造攻擊面」的教訓：
  `../maintenance/environment.md`
- 已驗證於：2026-09-04 Windows／2026-09-10 macOS，各為正負對照。

### codex_review.sh 呼叫 prompt 裡不能用反引號或直式雙引號
- 症狀：反引號 → `syntax error near unexpected token 'newline'`（Bash 當成 command substitution）；
  直式 ASCII 雙引號 → `ERROR: 無法解析路徑：<截斷後殘留文字>`，exit 1、**審查完全沒送出**。
- 根因：整個 prompt 是雙引號字串，反引號在其中仍會展開，未跳脫的 `"` 會提前結束字串。
- 正確方式：整個 prompt 改用單引號包，或寫成檔案再傳；內文標示一律用全形「」『』。
- 已驗證於：2026-08-25，同日兩次 review（反引號僅雜訊、直式雙引號整個失敗）。

### 判斷 review 是否真的讀到檔
- 看報告有沒有引用**只有讀檔才會知道的具體內容**（精確行號＋原文片段）；
  只有泛泛建議多半是降級後的臆測。附檔機制本身已由腳本保證（內嵌法，不再用 `@filepath`）。

### codex 同時回「Model metadata for X not found」與「not supported when using Codex with a ChatGPT account」（2026-11-19）
- 症狀：指定 `CODEX_MODEL` 後審查立刻 exit 1，stderr 同時出現這兩行
- 根因：**這個 codex CLI 的模型目錄裡沒有那個名稱**（CLI 太舊，或名稱寫錯），不是帳號類型擋模型。
  （2026-10-10 曾誤判成「ChatGPT 帳號不能用 sol」）
- 正確方式：先看名稱在不在目錄裡：`codex debug models | jq -r '.models[] | select(.visibility=="list") | .slug'`。
  不在就升級 codex，或改寫家族名（`CODEX_MODEL=sol`），核心腳本只會挑目錄裡有的版本
- 已驗證於：2026-11-19 macOS v0.170.0、ChatGPT 帳號登入：`gpt-6.1-sol`、`gpt-6.2-sol`、`gpt-6.2-astra` 都呼叫成功；
  2026-11-18 v0.167.2 用不存在的 `-m gpt-sol` 重現同一組錯誤。Windows 未重測

## macOS

### macOS 沒有內建 `timeout`（GNU coreutils 專屬），codex 腳本會直接 command not found
- 問題：`scripts/codex_review.sh`／`scripts/codex_implement.sh`
  多處用 `timeout N cmd`／`timeout -k 10 N cmd` 控制逾時，macOS 系統沒有這個指令（BSD
  userland 不含 GNU coreutils 的 `timeout`），腳本一執行就整段失敗
- 正確方式：`brew install coreutils` 後得到 `gtimeout`（GNU 版工具在 Homebrew 下一律加
  `g` 前綴，不覆蓋系統既有指令）；腳本開頭已加自動偵測：優先用 `timeout`（若日後裝了），
  查無則退回 `gtimeout`，都沒有就直接報錯並提示安裝指令，不會靜默錯誤
- 已驗證於：2026-08-28，安裝 coreutils 後 `codex_review.sh` 端到端跑通

## Windows

### 大 payload 送不進 agy／codex——Windows 命令列 32KB 上限（2026-09-03）
- 症狀：把大內容當**命令列參數**傳給 agy → `檔名或副檔名太長`；傳給 codex → exit 126、
  `node: Argument list too long`。行程根本沒被啟動，看起來像工具故障。
- 根因：Windows `CreateProcess` 命令列長度上限（約 32767 字元），與模型 context window 無關。
- 正確方式：**兩者都已改走 stdin**，直接用 wrapper 即可，不必自己繞道。
  agy＝`--print=` 空值＋stream-json 餵 stdin（實測 123KB）；
  codex＝`codex exec ... -` 並取 `PIPESTATUS[1]`（實測 129KB／約 6.3 分鐘）。
- **尺寸限制現在是「慢到不可用」不是「送不進去」**：88KB 那題在 `luna×high` 跑滿 1500 秒逾時。
- 細節（stream-json 欄位、錯誤訊息、為什麼不用 @filepath）：
  agy-cowork skill 的 `maintenance/interface-notes.md`、本 skill 的 `../maintenance/environment.md`
- 已驗證於：2026-09-03 真實 bug 評測

### Codex CLI on Windows — bash 找不到 codex（exit 127）
- 根因：codex 裝在 npm global（`%APPDATA%\npm`），bash 的 PATH 不含此路徑
- 正確方式：前置 npm global bin 再呼叫：
  ```bash
  PATH="/c/Users/<user>/AppData/Roaming/npm:$PATH" bash ~/.claude/skills/codex-cowork/scripts/codex_review.sh
  ```

### Codex workspace-write — 非 C: 磁碟機寫入全面失敗（孤兒 owner SID）
- 問題：`codex exec --sandbox workspace-write` 對 D: 等磁碟機專案所有寫入失敗
  （`apply_patch: Failed to write file`），根因是專案資料夾**或任一上層目錄**的 owner 是
  無法解析的孤兒 SID（舊 Windows 安裝殘留），unelevated sandbox 的 AccessCheck 因此失敗
- 判別：逐層檢查 `(Get-Acl <path>).Owner`（專案→父目錄→祖父目錄…不能只查專案本身），
  印出 `O:S-1-5-21-...` 原始 SID 而非 `DOMAIN\User` 即中獎
- 修復（系統管理員 PowerShell，只修壞掉那一層，不對整顆磁碟遞迴）：
  `icacls "<壞掉那層路徑>" /setowner "$env:USERNAME"`（用 `$env:USERNAME` 不要 `%USERNAME%`，
  後者是 cmd 語法在 PS 會失效）；DACL 不用動
- owner 正常但**特定子目錄**仍寫入失敗：用 `(Get-Acl <path>).Sddl` 與手足目錄比對 ACE。不一致時先請使用者確認那不是刻意設定，
  並備份 `icacls "<path>" /save "<專案外的備份檔>" /T /C`，再對該子目錄跑 `icacls "<path>" /reset /T /C` 重新繼承
  （會清掉底下所有自訂權限）。都要系統管理員權限，說明範圍並取得同意後由使用者執行；備份指令未在 Windows 實測
- 本機環境問題非上游 bug；已在兩個 D: 磁碟的專案上驗證

### `jq -r` 輸出 CRLF；codex 的 plugin MCP server 不能用 `-c` 覆寫（2026-09-24）
- 症狀：codex-cowork 審查（lockdown 預設）一律 exit 1，先報 `MCP server 名稱無法安全關閉：node_repl`，
  修掉後改報 `Error loading config.toml: invalid transport in mcp_servers.codex_app`
- 根因一：WinGet 版 jq 1.8.2 的 `-r` 以 `\r\n` 換行（`jq -r '.[].name' | od -c` 可見 `\r`），
  bash 逐行讀進來的值尾端帶 `\r`。根因二：`codex_app` 由桌面版內建 plugin 提供、不在
  `config.toml`，`-c mcp_servers.codex_app.enabled=false` 會生出沒有 transport 的殘缺項目
- 正確方式：`jq -r ... | tr -d '\r'`；要覆寫 MCP 設定時，用與 exec 相同的旗標列清單：
  `codex --disable plugins mcp list --json | jq -r '.[].name' | tr -d '\r'`
- 已驗證於：2026-09-24，Git Bash 5.x／codex-cli 0.156.1，`scripts/codex_exec_core.sh` lockdown

### codex sandbox 內所有指令 `CreateProcessAsUserW failed: 5`：挑到 Store 版 pwsh（2026-09-24）
- 症狀：實作模式回報「存取被拒、未修改任何檔案」但 wrapper exit 0；審查開 `CODEX_LOCKDOWN=0` 也跑不了任何指令
- 根因：codex 優先用 pwsh，這台只有 Store（MSIX）版，路徑解析到 `WindowsApps\pwsh.exe`，unelevated sandbox 的受限權杖啟動不了。
  9/13 仍正常、pwsh 9/11 就裝了，推測是 codex 升版後改挑 pwsh（未查證）
- 判別：`codex exec ... -o out.txt -` 叫它跑 `pwd`；把 PATH 中含 `WindowsApps` 的項目拿掉後重跑即成功（退回 `powershell.exe`）
- 正式修法：`scripts/codex_exec_core.sh` 在 Windows 上替 codex 子程序拿掉 WindowsApps 項目（輸出會標示），
  **並另裝 MSI 版 pwsh**（codex 先查 PATH、再查寫死的 `C:\Program Files\PowerShell\7\pwsh.exe`，
  `shell_detect.rs` rust-v0.156.1）。winget 的預設安裝包就是 MSIX，要明確指定 wix；
  會跳 UAC，**在 Claude Code 以外的終端機跑**（從 session 內跑會 1602 取消）：
  `winget install --id Microsoft.PowerShell --source winget --installer-type wix --force`
- 沒裝 MSI 版時退回 Windows PowerShell 5.1，implement 寫出的檔帶 UTF-8 BOM；裝了之後無 BOM 但為 CRLF
  （兩者皆 2026-09-24 實測 .py 產出；要給 bash 用的檔記得檢查換行）
- 已驗證於：2026-09-24，codex-cli 0.156.1；裝 MSI 後 sandbox 內回報 pwsh 7.6.6 Core、`C:\Program Files\PowerShell\7\pwsh.exe`

### 從 SSH 登入 Windows 跑：sandbox 內的指令以 `-1073741502` 結束、實作模式寫不進檔（2026-12-24）
- 症狀：審查開 `CODEX_LOCKDOWN=0` 時 shell 指令全部以 `-1073741502`（0xC0000142，程式啟動時初始化失敗）結束；
  實作模式的 `apply_patch` 回 `Failed to write file`。預設 lockdown 的審查不用工具，不受影響
- 根因：未確認。推測是 SSH 登入的 session 沒有桌面，codex 的 Windows sandbox 在那裡啟動不了子程序；
  兩個錯誤是不是同一個原因也還沒查。同一台、同一個帳號，從桌面的系統管理員終端機跑就正常
- 正確方式：要工具的審查與實作模式，從 Windows 桌面的終端機跑；SSH 只跑離線測試、閘門 `--probe` 與 lockdown 審查
- 已驗證於：2026-12-24，Windows 11、codex-cli 0.180.0，`tests/test_mode_isolation_e2e.sh` 在 SSH 與桌面終端機各跑一次；
  另外在 SSH 跑過 `tests/test_codex_exec.sh`、`tests/test_codex_lockdown_probe.sh` 與閘門 `--probe`
