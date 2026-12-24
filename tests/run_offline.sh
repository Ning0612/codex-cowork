#!/usr/bin/env bash
# 離線測試一次跑完：不呼叫模型、不用登入、不碰你的設定（家目錄換成用完即刪的暫存目錄）。
# macOS、Linux、Windows（Git Bash）都用這支；CI 跑的也是它。
#
#   bash tests/run_offline.sh
#
# 用 PYTHON=<路徑> 指定直譯器；預設找 python3，再找 python。
set -uo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) WINDOWS=1 ;; *) WINDOWS=0 ;; esac

# 清掉繼承來的設定：GIT_DIR 之類會讓測試裡的 git 寫到真的 repo，其餘會改變被測腳本的行為
for v in $(compgen -e | grep -E '^(GIT_|CODEX_|AGY_|XDG_CONFIG_HOME$)'); do unset "$v"; done

# 要真的跑得起來（Windows 的 python3 可能只是 Store 的空殼）、版本夠新、不是虛擬環境（安裝器不收）
PY=""
for c in "${PYTHON:-}" python3 python; do
    [ -n "$c" ] || continue
    if p="$("$c" -c 'import sys
if sys.version_info < (3, 11) or sys.prefix != sys.base_prefix: sys.exit(1)
print(sys.executable)' 2>/dev/null | tr -d '\r')" && [ -n "$p" ]; then PY="$p"; break; fi
done
[ -n "$PY" ] || { echo "ERROR: 找不到 python 3.11 以上（虛擬環境不算）；可以用 PYTHON=<路徑> 指定" >&2; exit 2; }

B="$(mktemp -d "${TMPDIR:-/tmp}/codex_offline.XXXXXX")" && B="$(cd "$B" && pwd -P)" && [ -n "$B" ] || exit 2
trap 'chmod -R u+rwx "$B" 2>/dev/null; rm -rf "$B" || echo "沒清乾淨：$B" >&2' EXIT
mkdir -p "$B/home" "$B/tmp" "$B/skill" || exit 2
# 只複製程式與測試：測試會在 skill 目錄裡寫紀錄，不能寫進真的那份
cp -R "$SKILL_DIR/scripts" "$SKILL_DIR/tests" "$B/skill/" || exit 2
export HOME="$B/home" TMPDIR="$B/tmp" PYTHONUTF8=1
if [ "$WINDOWS" = 1 ]; then
    USERPROFILE="$(cygpath -w "$HOME")" && TEMP="$(cygpath -w "$TMPDIR")" && [ -n "$USERPROFILE" ] && [ -n "$TEMP" ] || exit 2
    TMP="$TEMP"; export USERPROFILE TEMP TMP
fi

FAILED=""
run() {   # $1=名稱 $2=預期的 exit code；其餘是指令
    local name="$1" want="$2" rc start=$SECONDS; shift 2
    echo "===== ${name}"
    "$@" < /dev/null; rc=$?
    echo "===== ${name}：exit ${rc}（預期 ${want}），$((SECONDS - start)) 秒"
    [ "$rc" = "$want" ] || FAILED="${FAILED} ${name}"
}

S="$B/skill/scripts"; T="$B/skill/tests"
run install-gate 0 "$PY" "$S/install_codex_path_gate.py"
# 核可只能由人做，所以全新安裝一定停在「未核可」（exit 3）。其他問題也回 3，所以連原因一起驗
: > "$HOME/.codex/config.toml"
unapproved() {
    local out rc
    out="$("$PY" "$S/install_codex_path_gate.py" --probe 2>&1)"; rc=$?
    printf '%s\n' "$out"
    [ "$rc" = 3 ] && [ "$(grep -c '^  - ' <<< "$out")" = 1 ] && grep -q '尚未在 codex 中受信任' <<< "$out"
}
run probe-gate   0 unapproved
run path-gate    0 "$PY" "$T/test_codex_path_gate.py"
run exec         0 bash "$T/test_codex_exec.sh"
run lockdown     0 bash "$T/test_codex_lockdown_probe.sh"

[ -z "$FAILED" ] || { echo "失敗：${FAILED}"; exit 1; }
echo "離線測試全部通過"
