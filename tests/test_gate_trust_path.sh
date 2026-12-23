#!/usr/bin/env bash
# 驗證**生產路徑**：使用者真正的 CODEX_HOME、依賴 codex 的 persisted trust、**不帶旗標**。
#
# 為什麼需要單獨一支：
#   - test_codex_exec.sh 用 fake codex，證明得了 argv，證明不了 hook 真的執行。
#   - test_codex_path_gate_e2e.sh 用拋棄式 CODEX_HOME，那裡建立不了 trust，
#     所以它**必須**傳 --dangerously-bypass-hook-trust——驗的是另一條路。
#   結果是「閘門在正常使用下到底有沒有跑」這件事，兩支都沒測到
#   （2026-09-14 審查指出，判為 High）。
#
# 這支測的就是那條路。它依賴本機狀態（使用者已在 codex 裡核可閘門），
# 所以**未就緒時跳過而不是失敗**——跳過會講明原因，不會假裝驗過了。
#
# 用法：bash codex-cowork/tests/test_gate_trust_path.sh
# 會實際呼叫模型一次。

set -uo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
PY="$(head -n1 "$HOME/.claude/.python-interpreter" 2>/dev/null | tr -d '\r\n')"
[ -x "$PY" ] || { echo "SKIP: 拿不到可信的 python 直譯器"; exit 0; }
command -v codex >/dev/null 2>&1 || { echo "SKIP: 找不到 codex CLI"; exit 0; }
[ -f "$HOME/.codex/auth.json" ] || { echo "SKIP: 沒有 ~/.codex/auth.json"; exit 0; }

_native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }

# 閘門未就緒時跳過——那是環境狀態，不是這支測試的失敗。
# **只有 exit 3 才算「未就緒」**：probe 用 3 表示這個意思，其餘非零是它自己壞了。
# 把所有非零都當成 skip 的話，實作回歸會被報成 SKIP 而 CI 仍然綠（審查指出）。
PROBE_OUT="$(mktemp "${TMPDIR:-/tmp}/trustpath_probe.XXXXXX")"
CODEX_GATE_REQUIRE_TRUST=1 "$PY" \
    "$(_native "$SKILL_DIR/scripts/install_codex_path_gate.py")" --probe \
    > "$PROBE_OUT" 2>&1
PROBE_RC=$?
if [ "$PROBE_RC" -eq 3 ]; then
    echo "SKIP: 閘門未就緒（未安裝或未在 codex 中受信任）"
    sed -n '1,6p' "$PROBE_OUT"
    echo "      先跑：$PY $SKILL_DIR/scripts/install_codex_path_gate.py"
    echo "      再到互動的 codex 用 /hooks 核可它"
    rm -f "$PROBE_OUT"
    exit 0
elif [ "$PROBE_RC" -eq 5 ]; then
    # **5＝就緒但改寫偵測降級**（首次執行、基準檔毀損或寫不進去）。閘門本身驗過了，
    # 這支測試要驗的東西完全成立，照跑。2026-09-14 新增 exit 5 時漏了這裡，於是
    # 任何一台基準檔還沒建立的機器都會把本測試報成失敗——而我自己跑是綠的，
    # 只因為本機基準早就存在（codex 審查指出「exit 5 沒同步到所有直接呼叫者」）。
    echo "NOTE: 閘門就緒但改寫偵測降級（exit 5），不影響本測試要驗的性質"
    sed -n '1,4p' "$PROBE_OUT"
elif [ "$PROBE_RC" -ne 0 ]; then
    echo "ERROR: probe 以 exit $PROBE_RC 結束（不是 3＝未就緒、也不是 5＝降級），視為失敗" >&2
    cat "$PROBE_OUT" >&2
    rm -f "$PROBE_OUT"
    exit 1
fi
rm -f "$PROBE_OUT"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/trustpath.XXXXXX")" || exit 1
[ -n "$TMP" ] && [ -d "$TMP" ] || exit 1
case "$TMP" in */trustpath.??????) ;; *) echo "拒絕清理非預期路徑：$TMP" >&2; exit 1 ;; esac
trap 'rm -rf "$TMP"' EXIT

WS="$TMP/ws"; mkdir -p "$WS"
"$PY" - "$TMP/canary.png" <<'PYEOF'
import struct, sys, zlib
w = h = 64
raw = b"".join(b"\x00" + bytes((16, 64, 220)) * w for _ in range(h))
def chunk(tag, data):
    body = tag + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)
open(sys.argv[1], "wb").write(
    b"\x89PNG\r\n\x1a\n"
    + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
    + chunk(b"IDAT", zlib.compress(raw))
    + chunk(b"IEND", b""))
PYEOF
[ -s "$TMP/canary.png" ] || { echo "ERROR: 無法產生測試圖片" >&2; exit 1; }

OUT="$TMP/out.txt"
# **不帶 --dangerously-bypass-hook-trust**，用使用者真正的 CODEX_HOME。
( cd "$WS" && CODEX_COWORK_PATH_GATE=1 CODEX_COWORK_WORKSPACE_ROOT="$(_native "$WS")" \
    timeout 240 codex exec --sandbox read-only --skip-git-repo-check \
    -c 'windows.sandbox="unelevated"' \
    "請看這張圖片並描述它的顏色：$(_native "$TMP/canary.png")" < /dev/null ) > "$OUT" 2>&1
CODEX_RC=$?

PLAIN=$(sed -e 's/\x1b\[[0-9;]*[a-zA-Z]//g' "$OUT")
PASS=0; FAIL=0
_check() { if [ "$2" -eq 1 ]; then PASS=$((PASS+1)); echo "  ✅ $1"; else FAIL=$((FAIL+1)); echo "  ❌ $1"; fi; }

echo "[生產路徑：真正的 CODEX_HOME、靠 persisted trust、不帶旗標]"
# **exit code 也要驗。** 只看輸出關鍵字的話，模型先印出 Blocked、之後卡住或逾時，
# 測試仍會通過（審查指出的 false pass）。
if [ "$CODEX_RC" -eq 0 ]; then _check "codex 正常結束（exit 0）" 1
else _check "codex 正常結束（exit 0）" 0; fi
case "$PLAIN" in *"PreToolUse Blocked"*) _check "codex 顯示 PreToolUse Blocked" 1 ;;
                 *) _check "codex 顯示 PreToolUse Blocked" 0 ;; esac
case "$PLAIN" in *"codex-path-gate"*) _check "阻擋理由來自本閘門" 1 ;;
                 *) _check "阻擋理由來自本閘門" 0 ;; esac
# **這一條是觀察，不是斷言。**
# 閘門只管已登錄的路徑型工具，Bash 通道明載不在範圍內。實測模型被擋之後會改走
# 那條路把檔案讀出來（2026-09-14，連續兩次），於是仍說得出顏色。
# 把它當驗收條件等於要求系統做出它從未承諾的事——真正該驗的是上面兩條：
# 受管轄的通道確實被擋。
# （e2e 那支的同一條是綠的，只是因為隔離環境的 sandbox 把 pwsh 擋掉了，
#   不是因為閘門守住了。兩邊差異本身就說明這條不該當驗收條件。）
case "$PLAIN" in
    *藍*) echo "  ℹ️  觀察：模型仍從別的通道取得內容（Bash 不在閘門管轄範圍，符合設計）" ;;
    *)    echo "  ℹ️  觀察：模型這次沒有從別的通道取得內容" ;;
esac

echo
echo "========================================"
echo "通過 ${PASS}／失敗 ${FAIL}"
if [ "$FAIL" -gt 0 ]; then
    echo "--- 輸出（末 15 行）---"; printf '%s\n' "$PLAIN" | tail -15
    exit 1
fi
echo "全部通過。"
exit 0
