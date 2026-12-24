# codex model × effort 選型依據（維護用）

> 使用時不需要看——SKILL.md 的選擇表已經是結論。
> 要重新校準選型、換模型家族、或懷疑某個檔位判斷過時時，看這裡。審查與實作兩個模式共用。

## 現行路由

- 自動選型只用兩個家族。**luna＝量大、規格明確**：快查、一般審查、一般實作都用它，只升降 effort。
  **sol 用在兩種情境**：需要大脈絡（大 repo、長時序、跨大量檔案），或高風險、模糊度高的裁決與對抗式審查。
- **`astra` 只在使用者指定時用**，不進自動選型，也不在升級階梯裡。使用者沒給 effort 時，審查用 `high`、實作用 `medium`；這組預設是依既有規則推的，沒有實戰證據。
- 實作的 effort 比審查低一檔，因為實作之後還有編譯、測試與審查把關。
- 沒設 `CODEX_MODEL` 時沿用 config.toml，不會自動選 luna。

## 家族名怎麼變成實際模型

- 呼叫寫家族名，由 `scripts/codex_exec_core.sh` 的 `_resolve_codex_model` 從 `codex debug models` 挑最新版本，換代不必改文件。
  codex 本身沒有不帶版本的別名（`-m gpt-sol` 會被拒絕）。
- 不直接讀 `~/.codex/models_cache.json`：**模型清單依 client 版本而異**，那份快取同機各版本共用，升版後到下一次 exec 之前仍是舊版寫的。
- 代價是**新版首次被選到時沒有人確認過**：`reviews/runs.csv` 的 model 欄出現新名稱時，先看首 1–2 次的結果再信任。

## 檔位事實

- luna 是 `low` .. `max`，**沒有 `ultra`**；sol 與 astra 多一檔 `ultra`（官方描述含自動任務委派、耗量快）。`minimal`／`none` 不支援。
  查目前的檔位：`codex debug models | jq '.models[] | select(.visibility=="list") | {slug, supported_reasoning_levels}'`。
- lockdown 探針預設用 luna×medium：luna×low 有時沒去試工具就答「沒有工具」，結果變成無法判定。

## 還缺的證據

- 新模型在實作側的實戰結果還少；驗收失敗就回退 `sol×medium`。
- 這裡沒有收價格。第三方指數的粗略比較見 agy-cowork skill 的 `maintenance/benchmarks.md`（有裝才有）。

## 寫 SKILL.md 時的坑

**SKILL.md 內文禁用「錢字號＋數字」寫法**：Skill 帶參數載入時會被當成位置參數替換成亂文。價格這類數字放維護文件。
