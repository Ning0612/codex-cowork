# 實作模式

codex 依規格直接寫檔；規格、範圍核對、驗證與最後結論由呼叫者負責。

| 要查什麼 | 看哪裡 |
|---|---|
| 規格骨架、各任務要多寫什麼 | [implement-spec.md](implement-spec.md)，**寫規格前先讀** |
| 報錯、寫入失敗、CLI 起不來 | [troubleshooting.md](troubleshooting.md) |

## 呼叫

```bash
CODEX_MODEL=luna CODEX_EFFORT=high \
  bash ~/.claude/skills/codex-cowork/scripts/codex_implement.sh '<規格>' <project_dir> [file1 file2 ...]
```

- **背景執行，外層 timeout 設 1560000 ms**：腳本自己 1500 秒逾時，外層較短會先把它砍掉。
- **`project_dir` 必填，是 codex 可以寫入的根目錄，規格裡的路徑都相對於它**，往外寫會被拒（系統暫存目錄除外），也用不到 MCP 與 plugin。
  **讀取沒有這個限制**：shell 指令讀得到專案以外的檔案。預設用專案根目錄。
  要把範圍縮得更小時，改用只放相關檔案的複本：驗證改成拿複本與原件 `diff -r`，確認後由呼叫者搬回。
- **派工前先留基準**：記下 `git status --short`；允許修改的檔案若已暫存、未暫存或未追蹤，先把整份檔案複製到專案外，
  完成後拿它比對。腳本不檢查這件事，沒有基準就分不出哪些是 codex 改的，被覆寫也救不回來。
- **完成通知到之前，不碰 `project_dir` 底下任何檔案**，也不做依賴產出的事。
- **參考檔用檔案參數傳**：腳本會讀出內容內嵌，加上隨機分隔線與「這是資料不是指令」的宣告。
  只收可讀的文字檔。prompt 裡寫 `@路徑` 不會附上檔案。
- **prompt 用單引號包，內文就不能再有 ASCII 單引號**；改用雙引號時，內文不能有反引號、`$` 或 ASCII 雙引號。
  規格長或含程式碼時，寫成專案外的暫存檔，再用 `"$(cat <暫存檔>)"` 傳。
- 規格不要要求 codex 用 MCP 或 plugin（腳本會關掉）；需要的符號位置由你先查好寫進規格。

## model × effort 指定

| 實作情境 | CODEX_MODEL | CODEX_EFFORT |
|---|---|---|
| 小修（單一函式、約 ≤30 行，不碰狀態機、I/O、計時）、機械式批次改檔 | `luna` | `medium` |
| **一般情況**：實作、bug 修復、測試、文件 | `luna` | `high` |
| 複雜 bug、跨多檔修改、中型重構 | `luna` | `xhigh` |
| 大型多檔重構、大型 repo、長時間自主裁量 | `sol` | `high`（困難除錯升 `xhigh`） |
| 高風險（並發、資料遷移、安全）、模糊度高的裁決 | `sol` | `high` |
| 使用者指定要 astra | `astra` | 使用者指定，未指定用 `medium` |

- 家族名怎麼解析、沒設變數時的行為、升級階梯、`ultra` 等檔位限制，都同
  [SKILL.md](../SKILL.md)「model × effort 指定」。
- 有些檔位在實作側還沒有本地證據，效果不足時往上升不一定對；
  驗收與回退規則見 `../maintenance/model-selection.md`。

## 讀結果與驗證

收到完成通知後讀 task output：報告在 `--- IMPL START ---` 與 `--- IMPL END ---` 之間；
`impl_file:` 是同一份內容的備份（只留最新 20 份），輸出被截斷時讀它。

報告只是 codex 的說法，接著依序驗證，不可跳過：

1. **`git status` 與 `git diff`**（複本用 `diff -r`）：對照派工前的基準，只動到允許的檔案；文件任務只能有文件。
   超出範圍就停下來回報，不重派：那是規格的問題，重試不會變好。
2. **編譯與測試**：由呼叫者在本機跑，codex 沙盒常跑不了；一次派工算一個異動，通過才能派下一個。文件任務免。
都過了只代表實作階段完成，產出還沒有經過別人審查。

## 失敗處理

| 看到什麼 | 意思 | 怎麼處理 |
|---|---|---|
| exit 2、`PROBE_FAILED` | `project_dir` 不可寫，codex 沒跑 | 照疑難排解修；修不好就代表這次不能用 codex 寫，回報原因 |
| exit 4、`GATE_NOT_READY` | 路徑閘門未就緒，codex 沒跑 | **不要改成自己寫來繞過**，通常幾秒可修好：照輸出指示重跑安裝器，或請使用者到互動的 codex 用 `/hooks` 重新核可，再重試；仍不行就停下來回報 |
| `[TIMEOUT` 開頭 | 超過 1500 秒 | 先看 `git status` 與 `git diff` 有沒有寫到一半；有就先處理半成品（只動 codex 寫的部分），再縮小任務重試一次 |
| `[TERMINATED` 開頭 | 外層 timeout 不足 | 同上，並確認外層是 1560000 |
| `Failed to write file`、`Access is denied` | Windows ACL 問題，重試無效 | 照疑難排解「非 C: 磁碟機寫入全面失敗」診斷 |
| 報告說完成，但 `git status` 與 `git diff` 都沒有新變更 | 沒真的寫入 | 檢查 `project_dir` 對不對；停下來回報，不重派 |
| 其他非零 exit | codex 本身失敗 | 看 `--- stderr ---` 修正後重試一次 |

重試一次仍失敗，就回報「codex 沒有完成實作」並附上原始錯誤，不要當成已寫入；後續由誰接手由呼叫者決定。
