# codex-cowork

[English](README.md) | 繁體中文

[![Tests](https://github.com/Ning0612/codex-cowork/actions/workflows/tests.yml/badge.svg)](https://github.com/Ning0612/codex-cowork/actions/workflows/tests.yml)
[![Python](https://img.shields.io/badge/Python-3.11%2B-blue?logo=python&logoColor=white)](https://www.python.org/)
[![Platform](https://img.shields.io/badge/Platform-macOS%20%7C%20Linux%20%7C%20Windows-lightgrey)](#使用前要知道)
[![License](https://img.shields.io/badge/License-MIT-green)](LICENSE)

給 coding agent 用的 skill：請 [OpenAI Codex CLI](https://github.com/openai/codex) 當第二或第三視角的協作者，有兩個分開的模式。
能讀 `SKILL.md`、能跑 bash 的 agent 都能用：你平常用的 agent 主導並做決定，codex 提供獨立的看法。
主導的 agent 用的是別家模型時最有用；想要第三視角，把同一批材料也送給 [agy-cowork](https://github.com/Ning0612/agy-cowork)（Gemini）。

| 模式 | 入口 | 能寫哪裡 |
|---|---|---|
| 審查（預設） | `scripts/codex_review.sh` | 哪裡都不能 |
| 實作 | `scripts/codex_implement.sh` | 只有你指定的專案目錄與系統暫存目錄 |

兩支入口各自寫死自己的模式，沒有參數或環境變數能把審查變成可寫。

## 專案狀態

個人工具，為自己的日常審查而做，邊用邊維護；參數與輸出格式在版本之間可能會改。
獨立專案，與 OpenAI 沒有關聯，也未經其背書。

## 需要什麼

- [Codex CLI](https://github.com/openai/codex)，已登入
- `bash`、`git`、`jq`
- GNU `timeout`（macOS：`brew install coreutils`）
- Python 3.11 以上（路徑閘門用）

## 安裝

### 讓 agent 幫你裝（建議）

把這段話貼給 Claude Code、Codex 或其他能跑指令的 agent：

```text
幫我安裝 codex-cowork 這個 agent skill：https://github.com/Ning0612/codex-cowork
裝到你自己的 skill 目錄（Claude Code 是 ~/.claude/skills/codex-cowork）：還沒有就 clone 過去，已經在就不要覆蓋。
然後讀裡面的 INSTALL.md，照步驟做。
改我的設定檔或安裝其他軟體之前，先說明會改什麼，等我同意；要我親自做的步驟就停下來等我。
```

它會照 [INSTALL.md](INSTALL.md)（英文，寫給 agent 看的）做，並用你的語言跟你說明。這個 skill 會裝一個 hook，貼之前建議先看過那份檔。

### 自己裝

這一頁的指令都用 Claude Code 的 skill 目錄。用別的 agent 時，把 `~/.claude/skills` 換成它載入 skill 的目錄。

```bash
git clone https://github.com/Ning0612/codex-cowork.git ~/.claude/skills/codex-cowork
python3 ~/.claude/skills/codex-cowork/scripts/install_codex_path_gate.py
```

第一行也可以換成 `npx skills add Ning0612/codex-cowork -g -a claude-code`（[skills CLI](https://github.com/vercel-labs/skills)，`-a` 選 agent），
但它**不會裝閘門**，第二行還是要跑；而且用它重裝會清掉 `reviews/`、`impls/` 裡的紀錄。

不要用虛擬環境的 python 跑：安裝器會把這支的路徑記在 `~/.claude/.python-interpreter`，閘門之後固定用它
（已有可用的紀錄就沿用）。python 與 skill 的路徑都不能含空白。Windows 在 Git Bash 裡跑，沒有 `python3` 就打 `python`。

接著**由你親自**開一個新的互動 `codex`，輸入 `/hooks`，核可「檢查路徑範圍…」那一項。
這個閘門會擋下 codex 內建的檔案工具（例如看圖）開專案外的檔案。它不是安全邊界：shell 指令不歸它管（見[使用前要知道](#使用前要知道)）。
沒核可時，審查只會警告，實作會停在 exit 4。
搬動 skill 的位置之後要重跑安裝並重新核可。

移除時先跑安裝器加 `--uninstall`，再刪目錄。**順序不能反**：hook 還在、腳本卻不見了，codex 會擋下所有工具呼叫
（0.179.0 實測；真的發生時，手動從 `$CODEX_HOME/hooks.json`（沒設 `CODEX_HOME` 就是 `~/.codex/hooks.json`）刪掉 `owner` 是 `claude-codex-path-gate` 的那一項）。
如果你在它後面又裝了別的 hook，移除後那些 hook 的位置會變，codex 會把它們當成沒核可而略過；
安裝器會列出是哪幾個，請到 `/hooks` 重新核可。

## 使用

裝好後直接跟你的 agent 說「請 codex 審這份 diff」或「交給 codex 寫」。也可以自己跑：

```bash
CODEX_MODEL=luna CODEX_EFFORT=xhigh \
  bash ~/.claude/skills/codex-cowork/scripts/codex_review.sh '找出這份 diff 的錯誤' /tmp/change.diff
```

參數、模型選用表、怎麼讀結果見 [SKILL.md](SKILL.md)；實作模式見 [references/implement.md](references/implement.md)；
報錯見 [references/troubleshooting.md](references/troubleshooting.md)。

## 使用前要知道

- **內容會送到模型供應商。** 憑證、簽了 NDA 的材料不要送。
- 審查預設連讀檔工具都關掉，只看你附上的內容，以及 codex 自己會載入的 `AGENTS.md`；`CODEX_LOCKDOWN=0` 才會讓它自己讀 repo、跑指令，仍然不能改檔。
- **設了 `CODEX_LOCKDOWN=0`，或用實作模式時，codex 讀得到專案以外的檔案。** 它的 shell 指令能開你的帳號讀得到的任何檔案，
  讀到的內容會送到模型供應商。介意的話就用預設的審查，或在沒有敏感檔案的帳號、容器裡跑。
- 唯讀與寫入範圍靠 codex 的內部行為，codex 升版後請重跑[測試](#測試)的後兩條指令，會花 codex 額度。
- 每次呼叫的完整輸出留在 `reviews/`、`impls/`（各留最新 20 份），裡面有你的程式碼片段。兩個目錄都不進版控。
- 主要從 Claude Code 使用；其他 agent 應該也能用，但還沒逐一測過。
- 2026-12 用 codex-cli 0.180.0 在 macOS、Windows 11 的 Git Bash、WSL2 的 Ubuntu 24.04 測過，其他 Linux 發行版沒試過。

## 測試

```bash
bash tests/run_offline.sh                  # 不用登入的全部跑完：不花額度、不碰你的設定
                                           # （平台造不出條件的案例會講明略過，例如 Git Bash 的 symlink）
bash tests/test_mode_isolation_e2e.sh      # 真的呼叫 codex：審查寫不了檔、實作只寫得進專案
bash scripts/codex_lockdown_probe.sh       # 真的呼叫 codex：預設的審查讀不了檔、寫不了檔、跑不了指令
```

每次 push 到 `main` 和每個 pull request，GitHub Actions 都會在 Linux、macOS、Windows 跑 `run_offline.sh`。

`maintenance/` 是維護紀錄：為什麼這樣設計、踩過哪些坑。使用時不需要看。

## 授權

[MIT](LICENSE)
