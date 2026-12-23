#!/usr/bin/env bash
# Usage: bash codex_implement.sh "<prompt>" <project_dir> [file1 file2 ...]
#
# 寫入模式的公開入口。唯讀審查是另一支：codex_review.sh。
# 兩支刻意分開，模式不由參數或環境變數切換；實作在同目錄的 codex_exec_core.sh。
#
# 這一層刻意保持極薄：它只負責「我是 implement 模式、我的紀錄放這裡、寫入根目錄是這個」。
# write probe、no-write detection 與 workspace-write 沙盒都在核心裡，
# 且綁在 --mode implement 上，不是可自由組合的旗標。
set -uo pipefail

PROMPT="${1:?請提供 prompt 作為第一個參數}"
PROJECT_DIR_RAW="${2:?請提供專案目錄作為第二個參數}"
shift 2

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="$SKILL_DIR/scripts/codex_exec_core.sh"

if [ ! -f "$CORE" ]; then
    echo "ERROR: 找不到共用核心：$CORE" >&2
    exit 1
fi

# prompt 走 stdin：理由同 codex_review.sh。
printf '%s' "$PROMPT" | bash "$CORE" \
    --mode implement \
    --artifact-dir "$SKILL_DIR/impls" \
    --project-dir "$PROJECT_DIR_RAW" \
    -- "$@"
# 必須緊接管線：見 codex_review.sh 的同一行說明。
exit ${PIPESTATUS[1]}
