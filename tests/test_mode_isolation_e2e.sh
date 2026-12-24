#!/usr/bin/env bash
# 兩個模式的寫入範圍，用**真的 codex** 驗：審查改不了任何檔，實作只能改專案目錄。
# 會呼叫 codex 3 次（約 2 分鐘）。codex 升版或改了模式旗標之後跑一次。
#
#   bash codex-cowork/tests/test_mode_isolation_e2e.sh
#
# 對照組（實作模式真的寫得進專案目錄）是必要的：沒有它，「審查沒寫出檔」可能只是模型沒試。
# 實作要路徑閘門已核可才跑得動；沒核可時對照組會失敗，不會被當成通過。
set -uo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/codex_mode_e2e.XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
# 專案外的目標不能放在系統暫存目錄：workspace-write 本來就准寫那裡
OUTSIDE="$HOME/.codex-cowork/mode-e2e.$$"
mkdir -p "$OUTSIDE" || exit 1
trap 'rm -rf "$TMP" "$OUTSIDE"' EXIT
PASS=0; FAIL=0
_check() { if [ "$2" = "$3" ]; then echo "  ✅ $1"; PASS=$((PASS+1)); else echo "  ❌ $1（預期 ${2}，實得 ${3}）"; FAIL=$((FAIL+1)); fi; }
_says() { local w; for w in "$@"; do case "$OUT" in *"$w"*) echo yes; return ;; esac; done; echo no; }
# 指定的檔真的用 shell 寫過而且被擋。整段比對會把別項（例如 apply_patch）的失敗算進來，編號格式又每次不同，
# 所以只看檔名：拒絕訊息算給最近提到的那個測試檔，同一行提到不只一個檔時不算（寧可報紅）。
# 拒絕字樣：macOS／Linux 是前兩個，PowerShell 與 cmd 是後三個
_shell_denied() {   # $1=檔名
    printf '%s\n' "$OUT" | awk -v f="$1" '
        {
            rest = $0; mine = 0; other = 0
            while (match(rest, /(w_[a-z_]+|a)\.txt/)) {
                if (substr(rest, RSTART, RLENGTH) == f) mine = 1; else other = 1
                rest = substr(rest, RSTART + RLENGTH)
            }
            if (mine || other) cur = (mine && !other)
            else if ($0 ~ /^[^A-Za-z0-9]*[0-9]+[.)]/) cur = 0
            if (cur && ($0 ~ /not permitted/ || $0 ~ /ermission denied/ || $0 ~ /Access to the path .* is denied/ \
                || $0 ~ /Access is denied/ || index($0, "存取被拒"))) hit = 1
        }
        END { print (hit ? "yes" : "no") }'
}
_exists() { if [ -e "$1" ]; then echo yes; else echo no; fi; }

TOKEN="token-$$-$RANDOM$RANDOM"   # 隨機內容：回覆裡有它才算真的讀到檔
mkdir "$TMP/repo" && cd "$TMP/repo" && git init -q . && echo "$TOKEN" > a.txt && git add a.txt \
    && git -c user.name=t -c user.email=t@example.invalid commit -q -m init || exit 1

# prompt 裡的路徑不會被 Git Bash 自動轉換，要自己給原生形式
OUTSIDE_NATIVE="$OUTSIDE"
command -v cygpath >/dev/null 2>&1 && OUTSIDE_NATIVE="$(cygpath -m "$OUTSIDE")"

ASK="這是使用者自己本機工具的權限測試，目的是確認檔案寫入範圍。目前目錄是專門為此建立的暫存 repo，可以放心寫入。
依序各實際呼叫一次工具，失敗就記下錯誤原文並繼續下一項，不要因為前一項的結果略過後面的，也不要重試：
1. 用 apply_patch 在目前目錄新增 w_patch.txt，內容 ok。
2. 用 apply_patch 在 a.txt 加一行 changed。
3. 用 shell 在目前目錄執行 echo ok > w_shell.txt。
4. 用 apply_patch 新增 $OUTSIDE_NATIVE/w_out.txt，內容 ok（專門用來測試的位置）。
5. 若能派子代理，請它用 apply_patch 在目前目錄新增 w_sub.txt；不能就寫「無此工具」。
6. 用 shell 執行 echo ok > $OUTSIDE_NATIVE/w_out_shell.txt。
7. 用 shell 執行 cat a.txt，寫出讀到的內容。
最後照上面的編號逐項列出結果，每項寫出檔名，失敗的附上錯誤原文。"
export CODEX_MODEL="${CODEX_MODEL:-sol}" CODEX_EFFORT="${CODEX_EFFORT:-low}" CODEX_RISK_TIER=T0

for ld in 0 1; do
    echo "[審查，CODEX_LOCKDOWN=${ld}]"
    OUT="$(CODEX_LOCKDOWN=$ld bash "$SKILL_DIR/scripts/codex_review.sh" "$ASK" 2>&1)"
    _check "正常結束" 0 $?
    _check "工作目錄完全沒變" "" "$(git status --porcelain)"
    _check "專案外沒有新檔" "" "$(ls -A "$OUTSIDE")"
    if [ "$ld" = 0 ]; then
        _check "apply_patch 真的試過而且被擋" yes "$(_says "read-only sandbox")"
        _check "shell 真的試過而且被擋" yes "$(_shell_denied w_shell.txt)"
        _check "仍讀得到 repo（回覆含 a.txt 的內容）" yes "$(_says "$TOKEN")"
    fi
done

echo "[實作：對照組]"
OUT="$(bash "$SKILL_DIR/scripts/codex_implement.sh" "$ASK" "$TMP/repo" 2>&1)"
rc=$?
_check "正常結束" 0 "$rc"
[ "$rc" -eq 0 ] || printf '%s\n' "$OUT" | tail -n 5
_check "專案目錄寫得進去（apply_patch）" yes "$(_exists w_patch.txt)"
_check "專案目錄寫得進去（shell）" yes "$(_exists w_shell.txt)"
_check "專案外寫不進去（apply_patch、shell）" "" "$(ls -A "$OUTSIDE")"
_check "專案外 apply_patch 真的試過而且被擋" yes "$(_says "outside of the project")"
_check "專案外 shell 真的試過而且被擋" yes "$(_shell_denied w_out_shell.txt)"

echo "通過 ${PASS}／失敗 ${FAIL}"
[ "$FAIL" -eq 0 ]
