#!/usr/bin/env bash
# Usage: bash codex_review.sh "<prompt>" <file1> [file2 ...]
#
# 唯讀審查的公開入口。要 codex 寫檔是另一支：codex_implement.sh。
# 兩支刻意分開，模式不由參數或環境變數切換；實作在同目錄的 codex_exec_core.sh。
#
# 這一層刻意保持極薄：它只負責「我是 review 模式、我的紀錄放這裡」，
# 其餘全部交給核心。模式與沙盒權限的對應關係綁在核心的 profile 上，
# 這裡傳不出一個能讓唯讀審查取得寫入權限的組合。
set -uo pipefail

PROMPT="${1:?請提供 prompt 作為第一個參數}"
shift

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="$SKILL_DIR/scripts/codex_exec_core.sh"

if [ ! -f "$CORE" ]; then
    echo "ERROR: 找不到共用核心：$CORE" >&2
    exit 1
fi

# prompt 走 stdin：Windows CreateProcess 的 32KB 命令列上限對 wrapper→核心這一層
# 一樣成立（實測 36KB 即 exit 126）。核心也是這樣餵給 codex 的。
printf '%s' "$PROMPT" | bash "$CORE" \
    --mode review \
    --artifact-dir "$SKILL_DIR/reviews" \
    -- "$@"
# 必須緊接管線：中間插入任何指令都會重設 PIPESTATUS，讓 124（逾時）與非零 exit 靜默丟失。
exit ${PIPESTATUS[1]}
