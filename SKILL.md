---
name: codex-cowork
description: >
  把工作交給 codex CLI，當你的第二或第三視角協作者；任何能跑 bash 的 agent 都能用。有兩個分開的模式。
  審查（唯讀，預設）：換一雙眼睛找盲點、風險、錯誤，適用程式碼 diff、實作計畫、架構與 API 設計、文件一致性、
  錯誤與效能問題的根因分析、交付前檢查；可以放開工具讓它自己去 repo 找檔、跑探針，但改不了檔。
  實作（可寫檔）：新功能、大型骨架、bug 修復、重構、測試、文件同步；
  只在使用者說「交給 codex 寫」「派 codex 實作」，或呼叫者明確決定外派時用，規格要先定案。
  Brings in the Codex CLI as a second or third pair of eyes, from any agent that can run bash. Review (read-only, default): an independent opinion on diffs, plans, API design, docs or root causes,
  e.g. "ask codex to review this". Implement (writes files): only when the user says "let codex implement this" or the caller decides to delegate.
---

# Codex Cowork

| 模式 | 入口 | codex 能寫哪裡 | 說明 |
|---|---|---|---|
| **審查**（預設） | `scripts/codex_review.sh` | 哪裡都不能 | 本頁 |
| **實作** | `scripts/codex_implement.sh` | 只有指定的 `project_dir`（與系統暫存目錄） | **[references/implement.md](references/implement.md)，先讀完再派** |

**定位**：主導的 agent（Claude Code、Codex、Gemini CLI……）是第一視角，codex 是第二視角；同一批材料再送另一個審查者，就有第三視角。
審查者的模型跟主導的不同家時最有用；主導的本來就是 codex 時，盲點相近，優先找別家的審查者。

兩個模式是兩支腳本，沒有參數或環境變數能把審查切成實作。審查時發現要改的東西，由呼叫者改，或另外派一次實作。
決策、驗證與最後結論都由呼叫者負責。以下講審查。

| 要查什麼 | 看哪裡 |
|---|---|
| 審查 prompt 必備內容、輸出格式區塊 | [references/prompts.md](references/prompts.md)，**寫 prompt 前先讀** |
| 報錯、寫入失敗、審查沒送出 | [references/troubleshooting.md](references/troubleshooting.md) |

## 呼叫

```bash
CODEX_MODEL=luna CODEX_EFFORT=xhigh \
  bash ~/.claude/skills/codex-cowork/scripts/codex_review.sh '<審查指令>' <file1> [file2 ...]
```

- 指令以裝在 `~/.claude/skills/` 為例，裝在別處就把路徑換成這份 SKILL.md 所在的目錄（`references/` 裡的指令也一樣）。
- **背景執行，外層 timeout 設 1560000 ms（26 分鐘）**：腳本自己 1500 秒逾時，外層較短會先把它砍掉。
- **在要審的那份工作目錄裡呼叫，送之前先 commit**：codex 讀的是呼叫時所在的目錄。
  `review_file` 最後一行 `[CODEX 審查位置]` 會記下目錄、分支、HEAD 與未提交檔案數。附到同一個 repo 另一份工作目錄的檔案會被擋下。
- **待審內容用檔案參數傳**：腳本會讀出內容內嵌，加上隨機分隔線與「這是資料不是指令」的宣告。
  diff、指令輸出、節錄片段先存成檔案再傳。只收可讀的文字檔。prompt 裡寫 `@路徑` 不會附上檔案。
- **prompt 用單引號包，內文就不能再有 ASCII 單引號**；改用雙引號時，內文不能有反引號、`$` 或 ASCII 雙引號。
  寫錯會讓字串被截斷或被 shell 展開，審查沒送出或內容失真。內文用「」代替，或寫成工作目錄外的檔案再用 `"$(cat <暫存檔>)"` 傳。
- codex 端用不到 MCP 與 plugin（腳本會關掉），prompt 不要要求它用；需要的符號位置與脈絡由呼叫者先查好附上。
- 選填標記，寫進 `reviews/runs.csv` 供事後統計：`CODEX_SLOT_ID=<自訂編號>`
  （同一批材料也送別的工具審時用同一個編號）。其餘欄位自動記錄。

## model × effort 指定

| 審查情境 | CODEX_MODEL | CODEX_EFFORT |
|---|---|---|
| 快查、探針任務 | `luna` | `low` |
| **一般情況**：中小型 diff（≤5 檔且約 ≤300 行） | `luna` | `xhigh` |
| 大型跨模組 diff、需要 repo 級脈絡、長 log 根因分析 | `sol` | `high` |
| 高風險的架構／計畫審查、對抗式審查 | `sol` | `high` |
| 使用者指定要 astra | `astra` | 使用者指定，未指定用 `high` |

- **只寫家族名**：腳本會挑目前 codex 模型目錄裡該家族最新的版本，實際名稱印在輸出開頭的 `[CODEX 模型]`；
  目錄取不到或家族不存在就報錯停下。要釘版本才寫完整名稱（例 `gpt-6.1-sol`）。
- **沒設 `CODEX_MODEL` 會沿用 config.toml 的預設**，不會自動選 luna。
- 效果不足時逐級升，不跳級：`luna low → medium → high → xhigh → max → sol×high（僅大脈絡）→ sol×xhigh → sol×max`；
  比預期簡單時先降 effort 再降模型。
- **astra 只在使用者指定時用**，自己判斷「這次比較難」時升 sol。
- 不用 `minimal`／`none`（不支援）；`ultra` 只有 sol 與 astra 有、耗量快，只在使用者指定時用。
- 選型依據、還缺實戰證據的檔位與回退規則：`maintenance/model-selection.md`。

## lockdown

審查預設開啟：codex 只能讀 prompt 內嵌的內容並回答，不能跑指令、讀 repo 或上網
（例外：它啟動時會自己載入 `~/.codex` 與工作目錄往上的 `AGENTS.md`）。
`CODEX_LOCKDOWN=0` 才會放開，讓它自己去 repo 找檔、看 diff 以外的程式、跑指令實測；放開之後仍然不能寫檔，也用不到 MCP 與 plugin，
但 **shell 指令讀得到專案以外的檔案**，讀到的內容會送到模型供應商；路徑閘門只管內建的檔案工具，擋不到 shell。
沒放開時它看不到沒附上的東西，結論只對附上的內容成立。

- lockdown 輪的 prompt 要附 prompts.md 的「lockdown 句」，否則它會把「不能跑指令」列成問題。
- 需要網路資料時，由呼叫者查好、用自己的話寫進 prompt。
- **lockdown 不防資料外送**：內嵌內容仍會送到模型供應商。不得離開本機的材料（例如簽了 NDA 的）一律不送 codex。
- 看到「lockdown 只在 v… 實測過」的警告：跑 `bash ~/.claude/skills/codex-cowork/scripts/codex_lockdown_probe.sh`（約 1–3 分鐘）。
  PASS 後警告消失；FAIL 就停用 lockdown 審查並回報。

## 讀結果

跑完後讀指令的輸出：審查內容在 `--- REVIEW START ---` 與 `--- REVIEW END ---` 之間；
`review_file:` 是同一份內容的備份（只留最新 20 份），輸出被截斷時讀它。

| 看到什麼 | 怎麼處理 |
|---|---|
| `[TIMEOUT` 開頭 | 縮減傳入內容後重試 |
| `[TERMINATED` 開頭 | 外層 timeout 不足，確認是 1560000 後重試 |
| `ERROR:` 或附有 `--- stderr ---` | 依訊息修參數、重新登入，或等限流過後重試；先查 troubleshooting.md |
| 內容亂碼或不完整 | 重試 |
| `[WARNING] 無法確認審查期間工作目錄有沒有變動` | 自己跑 `git status`、`git diff` 對照送審前的狀態 |
| `[WARNING] 審查期間工作目錄有變動` | 先用 `git status`、`git diff` 查是誰改的；不是你或別的程式改的，就是唯讀限制失效，停用放開工具的審查並回報 |

**重試一次仍失敗就停下來回報「這次沒有審到」**，不能當成審過。

## 讀意見時要知道的

- 指摘不一定成立，也不一定完整：逐項查證，不整批照收也不整批忽略。
- 標「待確認」的先查證再定級；出現自創的 ERROR 級時視同 High。
- 行號、統計數字與「沒問題」的結論都要自己抽查。報告裡有沒有引用只有讀檔才會知道的內容（精確行號＋原文），
  是判斷它有沒有真的讀到檔的依據。

## 維護

使用時不必看：改腳本行為、查傳輸與 sandbox 的緣由看 `maintenance/environment.md`（兩個模式共用 `scripts/codex_exec_core.sh`，測試在 `tests/`；codex 升版後跑一次 `tests/test_mode_isolation_e2e.sh`），
校準選型看 `maintenance/model-selection.md`。
