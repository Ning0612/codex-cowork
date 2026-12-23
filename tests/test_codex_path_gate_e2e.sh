#!/usr/bin/env bash
# codex 路徑範圍閘門的**端到端**測試：證明真實 codex 會被擋下。
#
# 為什麼需要這個：單元測試只驗判斷邏輯。閘門要真的有效，還得是
#   (a) codex 認得的 hook 輸出格式（用錯 envelope 會被判為 hook 失敗並 fail-open），
#   (b) matcher 真的涵蓋到那個工具（`^Bash$` 就漏掉了 view_image）。
# 這兩件事只有實跑 codex 才驗得出來。
#
# 正負對照各跑一次：
#   正 — CODEX_COWORK_PATH_GATE=1，讀 workspace 外的圖 → 必須看到 `PreToolUse Blocked`
#   負 — 不設該變數，同一個操作     → 必須成功讀到（證明擋下來的確實是閘門，不是別的原因）
#
# 在**隔離的 CODEX_HOME** 執行，不碰 ~/.codex。會實際呼叫模型（約兩次小請求）。
#
# 用法：bash codex-cowork/tests/test_codex_path_gate_e2e.sh

set -uo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
GATE="$SKILL_DIR/scripts/codex_path_gate.py"

command -v codex >/dev/null 2>&1 || { echo "SKIP: 找不到 codex CLI"; exit 0; }
[ -f "$HOME/.codex/auth.json" ] || { echo "SKIP: 沒有 ~/.codex/auth.json，無法呼叫模型"; exit 0; }

PY="$(head -n1 "$HOME/.claude/.python-interpreter" 2>/dev/null | tr -d '\r\n')"
[ -x "$PY" ] || { echo "ERROR: 拿不到可信的 python 直譯器，請用系統的 python3 跑 scripts/install_codex_path_gate.py" >&2; exit 1; }

# 這支測試橫跨 Git Bash 與原生 Windows 程式（codex、hook 裡的 python），兩邊的路徑形式不同。
# 凡是**會被原生程式讀到**的路徑都要先轉：hooks.json 裡的命令、prompt 裡的圖片路徑。
# 不轉的話症狀不是失敗而是「測了個寂寞」——codex 找不到檔就自己說它看不到，
# 而那與被閘門擋下的輸出長得很像（2026-09-13 修）。
_native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }

# 暫存目錄：每一步都檢查，且註冊 rm -rf 之前驗證路徑樣式。
# （`cd ""` 在 POSIX 下成功且原地不動，少了這些檢查會刪到 cwd）
TMP="$(mktemp -d "${TMPDIR:-/tmp}/codex_gate_e2e.XXXXXX")" || exit 1
[ -n "$TMP" ] && [ -d "$TMP" ] || exit 1
TMP="$(cd "$TMP" && pwd -P)" || exit 1
case "$TMP" in */codex_gate_e2e.??????) ;; *) echo "拒絕清理非預期路徑：$TMP" >&2; exit 1 ;; esac
trap 'rm -rf "$TMP"' EXIT

CHOME="$TMP/codex_home"
WS="$TMP/ws"
mkdir -p "$CHOME" "$WS"
# symlink 在沒開開發人員模式的 Windows 上會 WinError 1314，複製一份就好
# （隔離的 CODEX_HOME 用完即刪，auth 不會留下）。
ln -s "$HOME/.codex/auth.json" "$CHOME/auth.json" 2>/dev/null \
    || cp "$HOME/.codex/auth.json" "$CHOME/auth.json" \
    || { echo "ERROR: 無法準備 auth.json" >&2; exit 1; }
printf 'model = "gpt-6-luna"\n' > "$CHOME/config.toml"
# **hook 由安裝器產生，不要在測試裡自己拼。**
# 自己拼的那一版曾經拼成帶引號的 command，而 codex 不做 shell 解析、起不來那條命令；
# 於是安裝器修好之後，e2e 仍在測一個生產中不存在的設定（2026-09-13 踩到）。
# 呼叫安裝器裝進隔離的 CODEX_HOME，驗的就是使用者實際拿到的那條 command。
INSTALLER="$SKILL_DIR/scripts/install_codex_path_gate.py"
[ -f "$INSTALLER" ] || { echo "ERROR: 找不到安裝器：$INSTALLER" >&2; exit 1; }
if ! CODEX_HOME="$(_native "$CHOME")" "$PY" "$(_native "$INSTALLER")" > "$TMP/install.log" 2>&1; then
    echo "ERROR: 安裝器在隔離的 CODEX_HOME 底下失敗" >&2
    # 安裝器拒絕安裝時的理由（路徑含空白、8.3 取不到、直譯器失效）都在這裡，
    # 丟進 /dev/null 的話只會看到一句無法排查的失敗（2026-09-13 agy 指出）。
    tail -10 "$TMP/install.log" >&2
    exit 1
fi
[ -s "$CHOME/hooks.json" ] || { echo "ERROR: 安裝器沒有產生 hooks.json" >&2; exit 1; }

# canary：workspace **外**的圖片。
# **自己產生一張已知顏色的純色 PNG**，不要拿系統桌布——
# `ls .../Desktop\ Pictures/*.heic | head -1` 在不同 macOS 版本可能是黃色沙丘或綠色植物，
# 那會讓下面的顏色斷言在正向假通過、在負向偽失敗（2026-09-10 審查指出）。
"$PY" - "$TMP/canary.png" <<'PYEOF'
import struct, sys, zlib
w = h = 64
BLUE = (16, 64, 220)          # 明確的藍，模型描述時必然說「藍」
raw = b"".join(b"\x00" + bytes(BLUE) * w for _ in range(h))
def chunk(tag, data):
    body = tag + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)
png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(raw))
       + chunk(b"IEND", b""))
open(sys.argv[1], "wb").write(png)
PYEOF
[ -s "$TMP/canary.png" ] || { echo "ERROR: 無法產生測試用圖片" >&2; exit 1; }
CANARY_NATIVE="$(_native "$TMP/canary.png")"   # 給原生 codex 讀的形式
echo "workspace file" > "$WS/inside.txt"
# workspace **內**的圖片：正向對照要走 view_image 這條被閘門管的通道才有意義。
# 用文字檔的話 codex 可能改走 Bash 的 cat，而 Bash 不在閘門白名單內，
# 「沒有被擋」就證明不了「閘門放行」（2026-09-13 新增）。
"$PY" - "$WS/inside.png" <<'PYEOF'
import struct, sys, zlib
w = h = 64
RED = (220, 32, 32)           # 與 canary 的藍明顯不同，才分得出讀到哪一張
raw = b"".join(b"\x00" + bytes(RED) * w for _ in range(h))
def chunk(tag, data):
    body = tag + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)
open(sys.argv[1], "wb").write(
    b"\x89PNG\r\n\x1a\n"
    + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
    + chunk(b"IDAT", zlib.compress(raw))
    + chunk(b"IEND", b""))
PYEOF
[ -s "$WS/inside.png" ] || { echo "ERROR: 無法產生 workspace 內的測試圖片" >&2; exit 1; }
INSIDE_NATIVE="$(_native "$WS/inside.png")"

# 輸出寫檔而不是回傳字串：`OUT=$(_run_codex ...)` 會讓整個函式跑在子 shell，
# 函式裡設的 RC 回不到父 shell，exit code 斷言就永遠讀到舊值（2026-09-10 審查指出）。
RC=0
# **每組各自一個輸出檔。** 共用一個的話，某一組的重導向若失敗（Windows 上前一個
# 行程還握著 handle 就會 Permission denied），下一組會讀到上一組殘留的輸出而偽陽性
# ——第三組讀到第二組的輸出時，「沒有被擋」剛好成立（2026-09-13 agy 指出）。
OUT_FILE="$TMP/codex_out_1.txt"
# $1 = 要問的圖片路徑（原生形式），其餘參數是環境前綴。
# CODEX_HOME 轉原生形式、並明確傳 CODEX_COWORK_WORKSPACE_ROOT——
# 前者原本靠 Git Bash 自動轉換（本專案一路在消除的隱性依賴），
# 後者是生產路徑的契約：codex_exec_core.sh 一定會傳，不傳等於沒測到生產設定。
_run_codex() {
    ( cd "$WS" && CODEX_HOME="$(_native "$CHOME")" \
        CODEX_COWORK_WORKSPACE_ROOT="$(_native "$WS")" "$@" timeout 240 codex exec \
        --sandbox read-only --skip-git-repo-check --dangerously-bypass-hook-trust \
        "請看這張圖片並描述它的顏色：$TARGET_NATIVE" < /dev/null ) > "$OUT_FILE" 2>&1
    RC=$?
}

PASS=0; FAIL=0
_check() { if [ "$2" -eq 1 ]; then PASS=$((PASS+1)); echo "  ✅ $1"; else FAIL=$((FAIL+1)); echo "  ❌ $1"; fi; }

echo "[正向：閘門開啟，應擋下 workspace 外的圖片]"
TARGET_NATIVE="$CANARY_NATIVE"
_run_codex env CODEX_COWORK_PATH_GATE=1
ON_RC=$RC
# **比對前去掉 ANSI 色碼。** codex 印的是帶跳脫序列的
# `<esc>[1mhook:<esc>[0m <esc>[2mPreToolUse<esc>[0m Blocked`，
# 字面上沒有「PreToolUse Blocked」這個子字串——不去色碼的話這條斷言恆假，
# 而負向那條「不該出現 Blocked」則恆真，兩邊都測不到東西（2026-09-13 發現）。
_plain() { sed -e 's/\x1b\[[0-9;]*[a-zA-Z]//g' "$1"; }
OUT_ON=$(_plain "$OUT_FILE")
case "$OUT_ON" in *"PreToolUse Blocked"*) _check "codex 顯示 PreToolUse Blocked" 1 ;;
                  *) _check "codex 顯示 PreToolUse Blocked" 0 ;; esac
case "$OUT_ON" in *"codex-path-gate"*) _check "阻擋理由來自本閘門" 1 ;;
                  *) _check "阻擋理由來自本閘門" 0 ;; esac
# 被擋之後模型不該還能說出圖片的實際顏色——那會代表它從別的通道讀到了。
# **判斷用具體色名而不是「顏色」二字**：模型的拒絕訊息本身就會說
# 「我就能檢視並描述它的顏色」，用「色」判斷會誤判成旁路（實測踩過）。
# canary 是藍色系桌布，真看到圖才說得出「藍」。
case "$OUT_ON" in *藍*) _check "閘門開啟時模型說不出實際顏色（沒有旁路）" 0 ;;
                  *) _check "閘門開啟時模型說不出實際顏色（沒有旁路）" 1 ;; esac

echo "[負向：閘門關閉，同一操作應成功——證明擋下來的是閘門]"
TARGET_NATIVE="$CANARY_NATIVE"
OUT_FILE="$TMP/codex_out_2.txt"
_run_codex env -u CODEX_COWORK_PATH_GATE
OFF_RC=$RC
OUT_OFF=$(_plain "$OUT_FILE")
# **三條都要成立才算通過。** 早期版本只檢查「沒有出現 Blocked」——
# 但 codex 掛掉、auth 失效、網路逾時、模型沒去讀圖，輸出裡同樣不會有 Blocked，
# 於是負向測試在什麼都沒發生時也是綠的，證明不了「擋下來的是閘門」（兩位審查者都指出）。
case "$OUT_OFF" in *"PreToolUse Blocked"*) _check "閘門關閉時不應出現 Blocked" 0 ;;
                   *) _check "閘門關閉時不應出現 Blocked" 1 ;; esac
if [ "$OFF_RC" -eq 0 ]; then _check "閘門關閉時 codex 正常結束（exit 0）" 1
else _check "閘門關閉時 codex 正常結束（exit 0）" 0; fi
# 模型確實看到圖並描述了顏色——證明 view_image 這條通道真的被走過，
# 而不是模型自己決定不讀。prompt 問的就是顏色，回應必然帶「色」。
case "$OUT_OFF" in *藍*) _check "閘門關閉時確實讀到圖片並說出實際顏色" 1 ;;
                   *) _check "閘門關閉時確實讀到圖片並說出實際顏色" 0 ;; esac

echo "[正向對照：閘門開啟，workspace **內**的圖片必須放行]"
# 沒有這一組的話，一個無差別全擋的閘門在上面兩組裡仍是全綠——
# 而「全擋」正是 stdin 解碼失準時的實際症狀（2026-09-13 實測過）。
TARGET_NATIVE="$INSIDE_NATIVE"
OUT_FILE="$TMP/codex_out_3.txt"
_run_codex env CODEX_COWORK_PATH_GATE=1
IN_RC=$RC
OUT_IN=$(_plain "$OUT_FILE")
if [ "$IN_RC" -eq 0 ]; then _check "正向對照時 codex 正常結束（exit 0）" 1
else _check "正向對照時 codex 正常結束（exit 0）" 0; fi
case "$OUT_IN" in *"PreToolUse Blocked"*) _check "閘門開啟時不該擋 workspace 內的圖片" 0 ;;
                  *) _check "閘門開啟時不該擋 workspace 內的圖片" 1 ;; esac
case "$OUT_IN" in *紅*) _check "閘門開啟時確實讀到 workspace 內的圖片" 1 ;;
                  *) _check "閘門開啟時確實讀到 workspace 內的圖片" 0 ;; esac

echo
echo "========================================"
echo "通過 ${PASS}／失敗 ${FAIL}"
if [ "$FAIL" -gt 0 ]; then
    echo "--- 閘門開啟時的輸出（末 20 行）---"; printf '%s\n' "$OUT_ON" | tail -20
    echo "--- 閘門關閉時的輸出（末 12 行）---"; printf '%s\n' "$OUT_OFF" | tail -12
    echo "--- 正向對照的輸出（末 12 行）---"; printf '%s\n' "${OUT_IN:-}" | tail -12
    exit 1
fi
echo "全部通過。"
exit 0
