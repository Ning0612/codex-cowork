# codex-cowork

[English](README.md) | 繁體中文

給 Claude Code 用的 skill：把工作交給 [OpenAI Codex CLI](https://github.com/openai/codex) 做，有兩個分開的模式。

| 模式 | 入口 | 能寫哪裡 |
|---|---|---|
| 審查（預設） | `scripts/codex_review.sh` | 哪裡都不能 |
| 實作 | `scripts/codex_implement.sh` | 只有你指定的專案目錄與系統暫存目錄 |

兩支入口各自寫死自己的模式，沒有參數或環境變數能把審查變成可寫。

## 需要什麼

- [Codex CLI](https://github.com/openai/codex)，已登入
- `bash`、`git`、`jq`
- GNU `timeout`（macOS：`brew install coreutils`）
- Python 3.11 以上（路徑閘門用）

## 安裝

### 讓 Claude Code 幫你裝（建議）

把這段話貼給 Claude Code：

```text
幫我安裝 codex-cowork 這個 Claude Code skill：https://github.com/Ning0612/codex-cowork
先看 ~/.claude/skills/codex-cowork 在不在：不在就把 repo clone 到那裡，已經在就不要覆蓋。
然後讀裡面的 INSTALL.md，照步驟做。
改我的設定檔或安裝其他軟體之前，先說明會改什麼，等我同意；要我親自做的步驟就停下來等我。
```

它會照 [INSTALL.md](INSTALL.md)（英文，寫給 agent 看的）做，並用你的語言跟你說明。這個 skill 會裝一個 hook，貼之前建議先看過那份檔。

### 自己裝

```bash
git clone https://github.com/Ning0612/codex-cowork.git ~/.claude/skills/codex-cowork
python3 ~/.claude/skills/codex-cowork/scripts/install_codex_path_gate.py
```

第一行也可以換成 `npx skills add Ning0612/codex-cowork -g -a claude-code`（[skills CLI](https://github.com/vercel-labs/skills)），
但它**不會裝閘門**，第二行還是要跑；而且用它重裝會清掉 `reviews/`、`impls/` 裡的紀錄。

不要用虛擬環境的 python 跑：安裝器會把這支的路徑記在 `~/.claude/.python-interpreter`，閘門之後固定用它
（已有可用的紀錄就沿用）。python 與 skill 的路徑都不能含空白。Windows 在 Git Bash 裡跑，沒有 `python3` 就打 `python`。

接著**由你親自**開一個新的互動 `codex`，輸入 `/hooks`，核可「檢查路徑範圍…」那一項。
這個閘門會擋下 codex 內建工具讀專案外的檔案。沒核可時，審查只會警告，實作會停在 exit 4。
搬動 skill 的位置之後要重跑安裝並重新核可。

移除時先跑安裝器加 `--uninstall`，再刪目錄。**順序不能反**：hook 還在、腳本卻不見了，codex 會擋下所有工具呼叫
（0.179.0 實測；真的發生時，手動從 `$CODEX_HOME/hooks.json`（沒設 `CODEX_HOME` 就是 `~/.codex/hooks.json`）刪掉 `owner` 是 `claude-codex-path-gate` 的那一項）。
如果你在它後面又裝了別的 hook，移除後那些 hook 的位置會變，codex 會把它們當成沒核可而略過；
安裝器會列出是哪幾個，請到 `/hooks` 重新核可。

## 使用

裝好後直接跟 Claude Code 說「請 codex 審這份 diff」或「交給 codex 寫」。也可以自己跑：

```bash
CODEX_MODEL=luna CODEX_EFFORT=xhigh \
  bash ~/.claude/skills/codex-cowork/scripts/codex_review.sh '找出這份 diff 的錯誤' /tmp/change.diff
```

參數、模型選用表、怎麼讀結果見 [SKILL.md](SKILL.md)；實作模式見 [references/implement.md](references/implement.md)；
報錯見 [references/troubleshooting.md](references/troubleshooting.md)。

## 使用前要知道

- **內容會送到模型供應商。** 憑證、簽了 NDA 的材料不要送。
- 審查預設連讀檔工具都關掉，只看你附上的內容；`CODEX_LOCKDOWN=0` 才會讓它自己讀 repo、跑指令，仍然不能改檔。
- 唯讀與寫入範圍靠 codex 的內部行為，codex 升版後請重跑下面的測試。
- 每次呼叫的完整輸出留在 `reviews/`、`impls/`（各留最新 20 份），裡面有你的程式碼片段。兩個目錄都不進版控。
- 2026-12 在 macOS、codex-cli 0.179.0 測過。Windows（Git Bash）的處理都在，但合併成兩個模式之後還沒在 Windows 重測。

## 測試

```bash
bash tests/test_codex_exec.sh              # 用假的 codex，不花額度
bash tests/test_codex_lockdown_probe.sh    # 同上
python3 tests/test_codex_path_gate.py      # 閘門與安裝器
bash tests/test_mode_isolation_e2e.sh      # 真的呼叫 codex：審查寫不了檔、實作只寫得進專案
```

`maintenance/` 是維護紀錄：為什麼這樣設計、踩過哪些坑。使用時不需要看。

## 授權

[MIT](LICENSE)
