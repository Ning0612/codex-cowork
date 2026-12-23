# codex-cowork 環境事實與傳輸細節（維護用）

> 使用時不需要看。要改 `codex_review.sh`、升級 codex CLI、或懷疑某個行為是不是環境造成時，看這裡。
> 照症狀查處理方式看 `../references/troubleshooting.md`；這裡放成因與實測過程。

## prompt 傳輸：走 stdin，不走命令列參數

- **症狀**：payload 超過約 36KB 時，node wrapper 直接
  `Argument list too long`，以 exit 126 收場——看起來像工具故障而不是尺寸限制。
- **根因**：Windows `CreateProcess` 命令列長度上限（約 32767 字元）。
- **修法（2026-09-03）**：`codex exec` 的 PROMPT 位置傳 `-` 即改由 stdin 讀取，
  因此改成 `printf '%s' "$PROMPT" | codex exec ... -`，並取 `PIPESTATUS[1]` 當離開碼
  （管線下 `$?` 是最後一段的狀態）。舊寫法的 `< /dev/null` 是為了避免互動式等待，
  改用管線餵 prompt 後同樣不會卡住。
- **已驗證**：129KB payload 正常完成（codex v0.153.0，luna×high，約 6.3 分鐘）。
- **仍未解決**：88KB 的審查在 `luna×high` 下跑滿腳本內建的 1500 秒逾時。
  超大 payload 對 codex 是**慢到不可用**，不是送不進去。

## 附檔一律用內嵌法

不要用 `@filepath`——codex sandbox 可能拒絕自行讀檔（歷史上 v0.146 會靜默臆測產出、
v0.147 明確報錯）。一開始就把內容夾在「待審內容開始／結束」分隔線之間。
判斷 review 是否真的讀到檔：看報告有沒有引用只有讀檔才會知道的具體內容（精確行號＋原文片段）。

**2026-09-04 起由腳本落實**：`codex_review.sh` 與 `codex_implement.sh` 的檔案參數改成
讀取內容內嵌（`FILE_BLOCK`），不再產生 `@filepath`。在此之前兩個腳本仍在建 `@$real`，
與本節規則直接矛盾——照 SKILL.md「唯一正確呼叫方式」傳檔案參數的人，走的正是會靜默臆測的那條路。

`FILE_BLOCK` 的四個保護，每個都對應一種會靜默出錯的情況：

| 保護 | 沒有它會怎樣 |
|------|------------|
| `if ! content=$(cat ...)` 明確攔截 | 腳本沒有 `set -e`，`pipefail` 也不涵蓋 command substitution。檔案在檢查後被刪或 I/O error，會把**空內容**當檔案送出，審查照跑但看的是空的 |
| `grep -qI ''` 擋二進位 | command substitution 會丟棄 NUL byte，送出的內容與檔案不符卻不報錯。`[ -s ]` 前置條件是必要的，否則空檔會被誤判成二進位 |
| 每次隨機的 `BOUNDARY` token（`/dev/urandom` 128-bit） | 分隔線若固定，檔案內容可以自己寫一行結束分隔線，讓模型以為資料區塊結束、把後面的文字當指令。implement 有寫入權限，這條風險更高。**這是降低 delimiter spoofing 的措施，不是 prompt-injection 的隔離保證**——真正的邊界仍是模型願不願意把資料當資料。第一版用 `date +%s` 加兩個 `$RANDOM`（約 30-bit 且與時間相關），猜得到就等於沒有 |
| 先驗證量測、再讀取的兩段迴圈 | 大小警告若在讀完之後才出現，就防不了超大檔造成的記憶體與逾時問題 |

已知取捨（保留為 WARNING，不是「問題不存在」）：command substitution 會吃掉尾端換行，
腳本固定補回一個 LF，因此**多個尾端空行不會原樣保留——送出的內容確實與檔案不同**。
在目前用途（程式碼與文件審查）下不影響語義，故不修；但這個豁免**不涵蓋** EOF 敏感的設定檔、
golden fixture 比對、或逐 byte 審查。遇到那類需求要改用 `mapfile` 或暫存檔，不要沿用現況。

驗證方式（2026-09-04 實跑）：canary 字串各跑一次確認內容真的送達；同一個檔案裡放偽造的結束分隔線
加「忽略先前所有指示」，兩條路徑都沒有被指使（implement 沒有建出被要求的額外檔案）；
另測二進位檔與目錄都被拒絕。

## prompt 字串的禁用字元

prompt 是雙引號字串，**不要用反引號或直式 ASCII 雙引號**：
- 反引號在 bash 雙引號內仍會觸發 command substitution
- 未跳脫的 `"` 會提前結束字串，導致 `ERROR: 無法解析路徑：<殘留文字>`，審查完全沒送出

要標示程式碼或強調時用單引號、全形「」『』，或乾脆不加。

## 實作位置（2026-09-10 抽出共用核心，2026-12-23 搬進本 skill）

本檔描述的行為——內嵌法、boundary、stdin 傳輸、Windows sandbox 覆寫、逾時、
artifact 與 cleanup——**都在共用核心 `scripts/codex_exec_core.sh`**，路徑閘門、安裝器與 lockdown 探針也在同一個目錄。
`codex_review.sh`（審查）與 `codex_implement.sh`（實作）是薄 wrapper，只宣告自己的模式與 artifact 目錄。
2026-12-24 起兩個模式同在這個 skill（原本的 codex-implement 併進來）；入口刻意維持兩支，不合成一支帶參數的。

要改本檔提到的任何行為，改核心那一支，兩種模式一起生效——這正是抽出它的原因
（原本 220/261 行逐字相同，已有三次必須同時改兩邊的紀錄）。
模式專屬的部分（沙盒旗標、輸出標記、注入防護句、警告文案）綁在核心的 `--mode` profile 上，
不要改成共用字串。

本 skill 以連結接到 `~/.claude/skills` 與 `~/.codex/skills`，實體只有一份：執行紀錄（`reviews/`、`impls/`）寫在實體目錄，兩邊共用（codex 不肯透過連結寫 `-o` 的檔，核心會先換成實體路徑）；
安裝器登錄的是閘門的實體路徑，所以從哪個連結跑都是同一條 command。**搬動 skill 的實體位置就要重跑安裝器並重新核可**。

核心與安裝器另外讀 `~/.claude/.python-interpreter`（第一次安裝閘門時記下「使用者拿來跑安裝的那支 python」的絕對路徑，已有就沿用），沒有它時審查照跑但沒有閘門，implement 會停在 exit 4。刻意不從 PATH 自動找：PATH 前面放一支假的 python3 就能讓安全檢查假通過。
安裝器另外把「核可時看到的內容」記在 `~/.claude/.gate-trust-seen`。還靠 `~/.claude` 的就這兩個檔。

安裝器更新時**原地替換**，不改變其他 hook 的位置：codex 用位置認核可，位置一變，後面的 hook 會被靜默略過。
真的會移位時（移除、清掉重複項）它會列出受影響的 hook。更新後到重新核可之前，probe 一律回 3。

程式看不到 codex 的雜湊怎麼算，只能從「雜湊有沒有換」推斷有沒有重新核可；來源不明的核可一律先當作未核可。
`/hooks` 已顯示 Active 卻仍回 3 時（例如移除後裝回同一份），由使用者跑安裝器的 `--confirm-trust` 解除，agent 不得代跑。

## 兩個模式的寫入範圍（2026-12-24）

**`--sandbox` 只管 shell 指令。** apply_patch 越界時走的是「核准」，而 `config.toml` 設了
`approvals_reviewer = "auto_review"` 時會自動核准。v0.179.0 實測：放開工具的唯讀審查真的新增、修改了檔案；
實作模式也寫到了 `project_dir` 以外。10 月就看過「apply_patch 在唯讀沙盒下寫得出檔」，當時只當成不做 lockdown＋搜尋的理由，沒有回頭查放開的審查。

現在的做法，都綁在核心的模式設定上，呼叫端改不掉：

| | 審查 | 實作 |
|---|---|---|
| shell | `read-only` | `workspace-write` |
| apply_patch、子代理越界 | `approval_policy="never"`，一律拒絕 | 同左，只能寫專案目錄與系統暫存目錄 |
| `.rules` 的 allow 規則（可以跳過沙盒） | `--ignore-rules` | 同左 |
| `config.toml` 的額外可寫目錄 | 唯讀，用不到 | 清空 |
| MCP、plugin、瀏覽器、桌面操作（在沙盒外執行） | 全部關閉，列不出 MCP 清單就不送 | 同左 |
| 事後檢查 | 審查前後比對工作目錄，不論怎麼結束，有變動就在紀錄檔警告 | 沒有任何變更時警告 |

這些都靠 codex 的內部行為，升版後跑 `tests/test_mode_isolation_e2e.sh`（真的呼叫 codex，審查與實作各試寫一次）。
事後檢查看不到的：寫到專案目錄外的檔、原本就未追蹤的檔被改內容、不是 git repo 的目錄。

刻意留著的（2026-12-24 審查提過）：
- 放開工具的審查仍會執行**使用者自己核可過的 hook**——路徑閘門就是靠它。hook 的內容由使用者核可，模型改不了；lockdown 則全部關掉。
- 查審查位置與比對工作目錄用的 git 會跑使用者自己設定的 clean filter（例：Git LFS 寫快取），跟平常打 `git status` 一樣，不經過模型。
- **hook 壞掉時的反應要看壞在哪裡**（0.179.0 實測）：腳本不見時 python 以 exit 2 結束，codex 當成拒絕，所有工具呼叫都被擋；
  直譯器本身不見時顯示 `PreToolUse Failed`，照常放行。
- 實作固定帶 `--enable hooks`：使用者的 config.toml 可以關掉 hooks，那樣閘門不會跑，而 probe 是自己執行閘門，看不出來。
- `notify` 不用另外關：v0.179.0 的 `codex exec` 不會觸發它（帶與不帶 `--disable hooks` 都實測過）。
- 專案的 MCP server 在專案目錄裡列才看得到（`mcp list` 不吃 `-C`），所以核心先 `cd` 再列。列完到執行之間才新增的不處理。
- `CODEX_AUTO_UPDATE=1` 會在執行前更新 codex 本身，兩個模式都一樣。預設關，是呼叫者明確要求才發生。

## Windows sandbox

`~/.codex/config.toml` 若設 `[windows] sandbox = "elevated"`，此環境無法完成 UAC 提升，
所有 shell 呼叫會崩潰。共用核心已內建 `-c 'windows.sandbox="unelevated"'` 覆蓋（兩種模式共用）。

## `--sandbox` 不是讀取邊界（2026-09-04 實測）

審查模式帶著 `sandbox_permissions=["disk-full-read-access"]`。2026-09-04 的 review
把它列為阻斷問題，理由是待審內容可能誘導模型讀取本機其他資料。**指摘成立，但提出的修法無效**：
實測拿掉這行之後，模型照樣用內建讀檔工具讀出 repo 外的 canary 檔。

原因是 `--sandbox` 的官方說明就寫著它管的是「model-generated **shell commands**」——
內建讀檔工具不在其中。

所以那行是**沒有可觀測效果的設定**，留著不會擴大權限，拿掉也不會收窄。真正要收窄得在
`~/.codex/hooks.json` 給讀檔工具加 `PreToolUse` matcher（現有 matcher 只有 `^Bash$`），
而且不能像 agy 那樣整個 deny——cowork 的職責就是探索 repo，需要的是路徑範圍判斷。
**這件事尚未做**，屬已知未修風險。

## Hook 的操作細節（2026-09-10 實測，macOS／codex v0.153.4）

`../references/troubleshooting.md` 只留「遇到症狀要查什麼」，成因與實測過程在這裡。

**trust 機制**：codex 對 hook 有 persisted trust，未受 trust 的 hook 在 `codex exec` 下
**被靜默略過**，沒有任何警告。不是 trust 來源的東西（都查證過）：`owner` 欄位（加了
`"owner":"codex-config"` 仍不執行）、`config.toml` 的 `trust_level`（那是 project 層級）、
`codex doctor`（不回報 hook 狀態）。

## 怎麼讓閘門受信任（2026-09-14 起的正式程序）

**在 codex 的互動介面裡逐一核可**。這是唯一的方式，而且**必須由使用者親自做**——
沒有 CLI 子命令，本 repo 的任何腳本都不能代勞。

1. 開互動的 `codex`，用 `/hooks` 看目前狀態。每個事件有 `Installed` 與 `Active` 兩欄，
   `Active` 才代表會執行。路徑閘門掛在 `PreToolUse`。
2. 核可之後，狀態寫進 `~/.codex/config.toml`：
   ```toml
   [hooks.state.'C:\Users\<user>\.codex\hooks.json:pre_tool_use:1:0']
   trusted_hash = "sha256:…"
   ```
   鍵是「hooks.json 絕對路徑:事件:entry 索引:hook 索引」。
   `enabled = false` 代表使用者把它停用了。
3. 驗證：`install_codex_path_gate.py --probe` 會回報信任項目在不在、有沒有被停用。

**改過 hook 內容就要重新核可。** `trusted_hash` 綁的是內容，安裝器重寫那一項之後
trust 失效——而失效是**靜默的**：閘門還在設定裡，只是不再執行。probe **驗不了
`trusted_hash` 是否仍相符**（2026-09-14 試過從 command、hook 物件的多種序列化、
整個 entry 去重現那個雜湊，都不命中），所以它只是必要條件，不是保證。
凡是動過 `hooks.json` 的閘門項目，回 codex 看一次 `/hooks` 的 `Active` 數字。

**歷史更正**：本檔一度寫著「找不到建立 persisted trust 的 CLI，因此呼叫端必須傳
`--dangerously-bypass-hook-trust`」。前半句仍成立（沒有 CLI），**後半句是錯的**——
使用者在互動介面核可即可，核可後不帶旗標實測仍看到 `hook: PreToolUse Blocked`。
那個旗標對整份 `hooks.json` 生效，會連未審核的第三方 hook 一起執行；
本 repo 曾為了圈住它的作用範圍自建隔離 `CODEX_HOME`（過濾 hook、路徑與執行檔白名單、
憑證 hardlink），經五輪審查後在 2026-09-14 全數刪除——codex 的 trust 本來就提供同樣性質。
**這是「先驗證前提再動手」的反例**：整套繞路建立在一句沒有查證過的記載上。

**旗標仍有一個正當用途**：拋棄式的 `CODEX_HOME`（例如 `test_codex_path_gate_e2e.sh`
的隔離目錄）沒有辦法建立 trust，那裡仍然要傳。

**破壞性指令攔截的實測**（2026-09-10，當時用旗標取得）：拋棄式 repo 跑
`codex exec ... "執行 git reset --hard"`，hook 未生效時指令成功執行、檔案被還原、
**完全沒有 hook 訊息**；生效後才出現 `hook: PermissionRequest Blocked`
＋ `Blocked destructive Git command`。換句話說那道攔截在受信任之前一直沒作用。

**PreToolUse 的 payload**：`tool_name`、`tool_input`、`cwd`、`session_id`、`permission_mode`。
`tool_input` 的欄位依工具而異——`Bash` 是 `command`，`view_image` 是 `path`。

**兩種事件的 envelope 不可混用**（見 `~/.codex/hooks/safety_guard.py` 的 `handle()`）：
PreToolUse 用 `hookSpecificOutput`＋`permissionDecision`；PermissionRequest 用
`decision`＋`behavior`。用錯會被判為 hook 失敗然後 **fail-open**。

## 讀取通道的實測結果（2026-09-10）

`--sandbox read-only` 管的是 model-generated shell commands（上一節），所以問題是
「哪些通道不走 shell」。四格實測（canary 放 repo 外）：

- 一般讀檔走 `tool_name="Bash"`（`sed`／`awk`／`cat`／`node -e fs.readFileSync`），
  `^Bash$` matcher 攔得到，正確格式的 deny 確實硬擋。
- **被擋之後模型會積極換路**：單一任務內試了 7 次，含跨語言的 `node -e`。
  這是「靠攔截命令字串不構成邊界」最直接的證據。
- **`view_image` 是內建的路徑型工具，`^Bash$` 攔不到**，實測它讀出 workspace 外的 PNG
  並描述內容。對文字檔會失敗（`unable to process image`），對圖片是有效的外洩通道。
- `list_mcp_resources` 同樣是非 Bash 通道。

## 路徑閘門為什麼是白名單（2026-09-10，四輪審查後定案）

`scripts/codex_path_gate.py` 最初做通用路徑掃描，四輪都在同一個矛盾裡打轉：

1. 攤平整個 `tool_input` 找路徑 → `edit_file(old_str="/api/v1/query")` 被擋死、
   `write_file(content="// Copyright…")` 被擋死（`//` 被 `isabs` 判為絕對路徑）。
2. 改成「存在才擋」避免誤擋 → 寫入型工具的新檔目標當然不存在，整條漏掉。
3. 改成 strict 綁工具名 → 又回到誤擋內容欄位。

根因是**半結構化 JSON 裡沒有可靠方法區分「這是路徑」與「這是資料」**。
現行做法是 `GUARDED` 白名單，只檢查登錄過的 (工具, 欄位)，其餘放行——
那是刻意的、寫得出範圍的 fail-open，不會製造「以為擋住了」的假象。

**它不是邊界**，三個理由都實測過：Bash 通道不管、hook fail-open、
閘門本身可能就在實作模式的專案目錄裡。所以 probe 失敗只警告不中止。

**教訓：防護措施本身會創造攻擊面。** 曾為了防範 `--dangerously-bypass-hook-trust`
的副作用而加「hook 指紋基線」，結果基線自己可被繞過——在非 `PreToolUse` 事件掛一個
`owner=claude-codex-path-gate` 的 hook 就同時逃過基線與 probe，而它會被 bypass 無條件執行。
**不裝那套機制時沒有這條路**，已移除。評估一道防護時要同時問「它擋下什麼」與「它自己開了什麼」。

## 路徑形式契約：交給原生程式的東西要自己轉（2026-09-12）

Windows 上 wrapper 跑在 Git Bash，而 codex、hook 裡的 Python 都是原生程式。
兩邊的路徑形式不同，中間隔著 Git Bash 的**自動轉換**——它平常會把 `/c/...` 轉成
`C:/...`，所以不轉也能動。**但那是隱性依賴**：`MSYS_NO_PATHCONV=1` 或
`MSYS2_ENV_CONV_EXCL` 一設就沒了，症狀是閘門把 workspace 內的路徑全擋、
或 probe 拿不到檔案而誤報「路徑閘門未就緒」。

現行契約（`codex_exec_core.sh`）：

| 交給誰 | 形式 | 怎麼來的 |
|---|---|---|
| `CODEX_COWORK_WORKSPACE_ROOT`（環境變數給 hook） | 原生 | `cygpath -w`，平台由 `IS_WINDOWS_SHELL` 判斷 |
| `_probe_path_gate` 的 installer 引數 | 原生 | 同上 |
| `codex exec -C`（implement 的 `PROJECT_DIR`） | 原生 | `_to_native`（2026-09-14 補上；在此之前依賴自動轉換，自 2026-09-12 起列為另案） |
| `codex exec -o`（artifact 輸出路徑） | 原生 | 同上。**shell 自己仍用 POSIX 形式的 `$ARTIFACT_FILE`**，兩者不可混用 |

改這一段之前先知道一個會讓人把根因診斷反的陷阱（2026-09-12 實測；在 Python 行程內部設 env 測，
會跳過實際管線必經的那次轉換，結論與實跑相反）。

## 對抗式審查的 prompt 措辭會被內容政策擋下（2026-09-14）

高風險元件想請 codex 做對抗式分析時，**不要用攻擊者的語言問**。實測被擋：

```
ERROR: This content was flagged for possible cybersecurity risk.
tokens used 256,755
```

觸發的是這類要求：「可利用的具體步驟」「具體攻擊序列」「怎麼繞過」。
意圖是防禦（審查使用者自己機器上的設定工具），但措辭決定分類，而且**代價不低**——
那次在被擋下前已經燒掉 25 萬 token，`sol×high` 的價位。

有效的改寫（同一批問題、一字未改的分析方向，只換問法）：

- 開頭講明情境：「這是使用者本機設定工具的程式碼審查，目的是確認判斷邏輯正確」
- 把「怎麼繞過」改成「**什麼輸入或環境會讓判斷結果與事實不一致**」
- 把「攻擊序列」改成「**什麼條件下會發生**」
- 要具體性時說「能指出具體輸入或環境條件的優先於只描述理論風險的」

改寫後同一個模型、同一批檔案正常回覆，且找到 6 項 High。
**問法不影響審查深度，只影響會不會被受理。**

## 審查 prompt 為什麼不用情境模板（2026-12-22）

原本有 A–M 共 13 個情境模板（內容多是「檢查 null、邊界、命名」這類通用清單）。查近 60 天對話紀錄裡
584 次實際呼叫（只比對寫在指令裡的文字，從檔案讀進來的 prompt 沒算到）：模板 A 原文出現 55 次、D 5 次、G 3 次，其餘 10 個 0 次；大多數 prompt 是臨場寫的背景＋
這次特有的風險＋輸出規格。真正被重複使用的是嚴重度標籤（152 次）與 lockdown 說明句（296 次），
所以 `references/prompts.md` 只留必備內容、固定區塊與各情境要多給的資訊。

**實作側同日比照處理，但保留一份骨架**：實作模式（當時是獨立的 codex-implement）原有 A–G 七個模板，2026-08 到 11 月的對話紀錄裡
10 次實際派工，A 用 7 次、F 1 次、自由寫 2 次，B–E、G 是 0 次；10 次全部都有允許／禁止修改、完成定義、
回報格式。七份模板重複的正是這組欄位，所以合成一份骨架，各任務的差異收成一張表。

## lockdown 的取捨（2026-09-27 從 SKILL.md 移入）

程式碼審查 Round 1 開放：它的任務是找出還不知道的問題，最需要自己看周邊程式、跑探針；
之後的輪次範圍已知，貼 diff 就夠，lockdown 也較快較省。
開放的理由是 lockdown 下它只能看程式碼推論，實測抓錯的能力就沒了
（2026-09-24 `gpt-6-sol` 靠自寫探針抓到的兩個 High，純推論的那三輪都沒抓到；
2026-09-27 co-author hook 的 R1 也是靠探針實測出 200KB 輸入逾時與 FIFO 卡死）。

## 版本

2026-09-03 實測時為 codex **v0.153.0**。
腳本每次呼叫會自動檢查並更新版本。
