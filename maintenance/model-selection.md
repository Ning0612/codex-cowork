# codex model × effort 選型依據（維護用）

> 使用時不需要看——SKILL.md 的選擇表已經是結論。
> 要重新校準選型、換模型家族、或懷疑某個檔位判斷過時時，看這裡。
> **審查與實作兩個模式共用這份**。

## 現行路由（2026-09-24）

- 自動選型只用兩個模型家族：`luna`（一般情況選它；但腳本在未設 `CODEX_MODEL` 時沿用 config.toml，不會自動選 luna）與 `sol`；
  第三個家族 `astra` 只在使用者指定時用（見下方）。effort 的分層與升級階梯見 `SKILL.md` 與 `references/implement.md`。
  2026-11-18 起呼叫一律寫家族名，由 `scripts/codex_exec_core.sh` 的 `_resolve_codex_model` 從 `codex debug models` 挑最新的版本
  （當天解析為 `gpt-6-luna`／`gpt-6.2-sol`）；換代不必再改文件，但**新版首次被選到時沒有人確認過**，
  所以 runs.csv 的 model 欄出現新名稱時，照下方「尚未補齊的證據」累積首 1–2 次實戰結果。
- **luna＝量大、規格明確**：快查、一般審查、一般實作都用它，只升降 effort。
- **sol 涵蓋兩種情境**：①需要大脈絡（大 repo、長時序、跨大量檔案）；②高風險或模糊度高的裁決、對抗式審查。
- 依據（使用者告知）：這一代能力持平到略升、價格較低。具體價格與 AA Index 尚未查證，待補。
- **`astra` 只在使用者指定時用**（2026-11-19）：寫家族名 `astra`（當天解析為 `gpt-6.2-astra`），
  不進自動選型、也不在升級階梯裡。使用者沒給 effort 時，審查用 `high`、實作用 `medium`（沿用「實作比審查低一檔」）；
  這組預設是依既有規則推的，**沒有實戰證據**，首次結果照下方「尚未補齊的證據」記錄。
- 實作 effort 比審查低一檔，因為實作的品質網在後續 cowork ＋編譯測試。

## 檔位事實（2026-09-24 以 codex v0.156.1 models_cache 查證）

- luna 家族（2026-11-18 仍只有 `gpt-6-luna`）的檔位是 `low` .. `max`，**沒有 `ultra`**。
- `ultra` 只有 sol 與 astra 支援（2026-11-18 的 `gpt-6.2-sol`、2026-11-19 的 `gpt-6-astra`／`gpt-6.2-astra` 都是 low..max＋ultra），
  官方描述含自動任務委派、耗量快，僅在手動指定時使用。
- `minimal`／`none` 現行模型不支援。
- **2026-09-30 `gpt-6-sol` → `gpt-6.1-sol`**：codex-cli 0.159.2 的 models_cache 列出 `gpt-6.1-sol`（low..max＋ultra），
  `codex exec -m gpt-6.1-sol` 實呼叫成功。**模型清單依 client 版本而異**：同機的 0.153.4／0.150.1
  寫進同一份 `~/.codex/models_cache.json` 時看不到它，所以查快取前先看 `client_version` 欄；
  cowork／implement 腳本走 PATH 上的 `/opt/homebrew/bin/codex`。
- **2026-11-18 `gpt-6.1-sol` → `gpt-6.2-sol`**：codex-cli 0.167.2 的 models_cache（`client_version` 0.167.2，
  2026-11-18 抓取）列出 `gpt-6.2-sol`（low..max＋ultra，context 500000，描述「Fast, go-to model for coding and
  everyday work」），`gpt-6.1-sol` 改標「Previous generation」但仍可呼叫；`codex exec -m gpt-6.2-sol`（low）實呼叫
  成功（macOS，ChatGPT 帳號登入，exit 0）。同一份清單新增 `gpt-6.2-astra`（描述「Our most capable model for
  complex coding and professional work」，context 272000），luna 仍只有 `gpt-6-luna`；兩者都未調整路由。
  同日改成家族名自動解析：codex 本身沒有不帶版本的別名（`-m gpt-sol` 實測回
  `Model metadata for gpt-sol not found` ＋ `not supported when using Codex with a ChatGPT account`），
  所以由核心腳本解析。資料來源是 `codex debug models`（執行檔自己刷新並輸出目錄，約 0.02 秒、不呼叫模型），
  不直接讀 `models_cache.json`——那份快取同機各版本共用，升版後到下一次 exec 前仍是舊版寫的（Round 1 審查後改）。
  這組錯誤訊息跟疑難排解 2026-10-10 那條「ChatGPT 帳號不能用 sol」相同——那條已於 2026-11-19 更正，見下一條。
- **2026-11-19 codex-cli 0.167.2 → 0.170.0（使用者升級）**：模型目錄不變（sol 仍解析為 `gpt-6.2-sol`、luna 為 `gpt-6-luna`），
  `astra` 解析為 `gpt-6.2-astra` 並以 ChatGPT 帳號實呼叫成功（low，exit 0），之後納入「指定時才用」。
  同日以 ChatGPT 帳號直接呼叫 `gpt-6.1-sol` 成功，證實帳號類型沒有擋 sol；2026-10-10 那條換成更正後的判別方式（`../references/troubleshooting.md`）。
  lockdown 探針：預設的 `luna×low` 對照組沒有真的去試工具就答「沒有工具」，結果是 exit 2（無法判定）；
  `CODEX_MODEL=sol` 重跑 PASS。同一支核心腳本開 `CODEX_LOCKDOWN=0` 時 luna 與 sol 都執行得了 `pwd`，所以是模型偷懶，不是工具被拿掉。
  之後 luna×low 再跑一次 PASS（兩次中一次無法判定），luna×medium 連跑兩次 PASS，探針預設因此改成 luna×medium（可用 `CODEX_EFFORT` 覆寫）。

## 尚未補齊的證據

- **本地實戰證據要重新累積**：既有的實戰紀錄都是前一代模型跑的。
  新組合先看首 1–2 次實戰結果再信任；實作側驗收失敗則回退 `sol×medium`。
- 價格與 AA Index（見上）。

## 撰寫這份文件時的坑

**SKILL.md 內文禁用「錢字號＋數字」寫法**：Skill 帶參數載入時會被當成位置參數替換成亂文
（2026-07-12 實測）。價格數字因此寫在這裡而不是 SKILL.md。

## 相關

- 傳輸與呼叫層的已知坑 → `../references/troubleshooting.md`
