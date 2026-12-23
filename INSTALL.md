# 安裝 codex-cowork（給 agent 照做）

使用者請你安裝這個 skill 時，照順序做。人要自己裝，看 [README.md](README.md#安裝) 就好。

- 標「**使用者做**」的步驟你不能代勞：停下來，把要做的事原樣告訴使用者，等他說做完了再繼續。
- 指令失敗就停下來回報原文，不要換方法繞過。
- 缺工具時先告訴使用者缺什麼、打算怎麼裝，同意了才裝。

## 1. 取得檔案

- `~/.claude/skills/codex-cowork` 不存在：
  `git clone https://github.com/Ning0612/codex-cowork.git ~/.claude/skills/codex-cowork`。
  抓不到（私有 repo）就用使用者現有的 git 或 `gh` 登入，不要向使用者要 token。
- 已經存在：不要覆蓋或刪掉。你剛剛才 clone 的就往下做；是這個 repo 的舊版而且 `git status --short` 沒有輸出，問過使用者再
  `git pull --ff-only`；其他情況停下來，把看到的告訴使用者。

## 2. 檢查環境

以下都要成立。Windows 一律在 Git Bash 裡跑；沒有 `python3` 就把後面每一步的 `python3` 都換成 `python`。

| 要有 | 怎麼確認 |
|---|---|
| `bash`、`git`、`jq` | `command -v bash git jq` 印出三行 |
| GNU `timeout` | `command -v timeout || command -v gtimeout`；macOS 沒有就是缺 `coreutils`（`brew install coreutils`） |
| Codex CLI，已登入 | `codex login status`。沒登入就停下來，由**使用者做**：自己跑 `codex login` |
| Python 3.11 以上 | `python3 --version`。Homebrew、python.org 或系統內建的都可以，只要不是虛擬環境裡的，而且路徑不含空白 |

## 3. 裝路徑閘門

先告訴使用者接下來會改什麼，他同意才跑：

- 在 `~/.codex/hooks.json`（有設 `CODEX_HOME` 就是那底下的）加一個 hook，擋下 codex 內建工具讀專案外的檔案。
  原本的 hook 都保留；檔案已經存在時會先備份，備份路徑會印出來。
- 把這支 python 的路徑記到 `~/.claude/.python-interpreter`（已有可用的紀錄就不動）。
- 之後驗證時會把閘門的指紋記到 `~/.claude/.gate-trust-seen`，用來發現閘門被改過卻沒重新核可。

```bash
python3 ~/.claude/skills/codex-cowork/scripts/install_codex_path_gate.py
```

離開碼要是 0。輸出若列出「其他位置變了的 hook」，記下來，下一步一起核可。

## 4. 核可閘門（**使用者做**）

請使用者開一個**新的**互動 `codex`，輸入 `/hooks`，核可「檢查路徑範圍…」那一項，以及上一步列出的其他 hook。

這一步是要讓人親眼看過會執行什麼。不要替使用者操作，不要自己改 codex 的信任設定，不要跑 `--confirm-trust`，
也不要用 `--dangerously-bypass-hook-trust`。

## 5. 驗證

使用者說核可完了再跑：

```bash
python3 ~/.claude/skills/codex-cowork/scripts/install_codex_path_gate.py --probe
```

| 離開碼 | 意思 |
|---|---|
| 0 或 5 | 裝好了 |
| 3 | 還沒就緒，多半是沒核可，回到第 4 步。`/hooks` 明明已經顯示 Active，就請**使用者**自己跑同一支加 `--confirm-trust` |
| 其他 | 停下來回報輸出，並看 [references/troubleshooting.md](references/troubleshooting.md) |

## 6. 回報

告訴使用者：裝在哪裡、改了哪些檔、備份在哪（原本沒有那個檔就沒有備份）、驗證的離開碼。再提醒三件事：

- 之後說「請 codex 審這份 diff」或「交給 codex 寫」就會用到它。沒反應就重開 Claude Code。
- 送審的內容會傳到 OpenAI，憑證和簽了 NDA 的材料不要送。
- 移除時先跑安裝器加 `--uninstall` 再刪目錄；反過來做，codex 的所有工具呼叫都會被擋。
