#!/usr/bin/env bash
# codex 執行器的 characterization test（Phase 0）。
#
# 用途：在抽出共用核心**之前**把現況行為釘住，抽出**之後**用同一份測試證明行為不變。
# 所以本檔的斷言描述的是「現在就是這樣」，不是「應該這樣」——
# 任何一條在重構後變紅，都要先確認是刻意的行為變更，而不是漂移。
#
# 測法：把被測腳本複製進隔離的目錄樹，並用 fake `codex`／`npm` 攔截 argv 與 stdin。
#   - 隔離目錄樹：腳本用 BASH_SOURCE 推導 SKILL_DIR，複製到 <tmp>/skill/scripts/ 之後
#     artifact 就落在 <tmp>/skill/reviews/，不會污染真實的 reviews/、impls/，
#     也不會觸發 cleanup 去刪真實紀錄。這同時把「artifact 路徑怎麼推導」本身也測了。
#   - fake codex：不真的呼叫模型。argv 與 stdin 寫成檔案供斷言，
#     回傳結果由 FAKE_CODEX_MODE 控制（success｜empty｜fail｜timeout）。
#
# 用法：bash codex-cowork/tests/test_codex_exec.sh [-v]
#   -v 印出每個案例的實際輸出，除錯用。
#
# 刻意不涵蓋（需要真實 codex 或另一個平台，不在本檔範圍）：
#   - 真實模型回應的內容品質
#   - Windows Git Bash 的路徑與 32KB argv 上限（那條只能在該平台測）
#   - 真正的 1500 秒逾時（用 fake 的 exit 124 代替）

set -uo pipefail

VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"   # skill 自己的目錄，不假設它叫什麼名字
GATE_PY="$(head -n1 "$HOME/.claude/.python-interpreter" 2>/dev/null | tr -d '\r\n')"
REVIEW_SRC="$SRC/scripts/codex_review.sh"
IMPL_SRC="$SRC/scripts/codex_implement.sh"

PASS=0
FAIL=0
FAILED_NAMES=""

# ---------- fixture ----------

# 路徑一律取實體路徑（pwd -P）。macOS 的 /var 是 /private/var 的 symlink，而被測腳本內部
# 用 realpath 解析參數、用 cd+pwd 推導 SKILL_DIR——兩者都會吐出 /private/var 形式。
# 測試若拿 mktemp 原樣的 /var 路徑去比對，會全部對不上，而症狀看起來像被測腳本壞了。
#
# **這一段的每一步都要檢查，因為結尾是 rm -rf。**
# 原本寫成 `TMP_ROOT="$(cd "$(mktemp -d ...)" && pwd -P)"` 是一個災難級的陷阱：
# `cd ""` 在 POSIX 下**成功**且原地不動（實測 exit 0），所以 mktemp 一旦失敗，
# 整個運算式就回傳**目前工作目錄**——也就是 repo 根——然後 EXIT trap 會 rm -rf 掉它。
# 2026-09-10 在受限環境實際觸發過這條路徑，靠 sandbox 才沒有真的刪掉。
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/codex_exec_test.XXXXXX")" || {
    echo "ERROR: mktemp 失敗，無法建立測試用暫存目錄" >&2; exit 1; }
if [ -z "$TMP_ROOT" ] || [ ! -d "$TMP_ROOT" ]; then
    echo "ERROR: mktemp 回傳的不是有效目錄：[${TMP_ROOT}]" >&2; exit 1
fi
TMP_ROOT="$(cd "$TMP_ROOT" && pwd -P)" || {
    echo "ERROR: 無法解析暫存目錄的實體路徑" >&2; exit 1; }
# 最後一道保險：註冊 rm -rf 之前，確認這個路徑真的長得像本測試建立的暫存目錄。
# 前面每一步都檢查過了，這條是為了「將來有人改動上面幾行」而存在的。
case "$TMP_ROOT" in
    */codex_exec_test.??????) ;;
    *) echo "ERROR: 暫存路徑不符預期樣式，拒絕註冊清理 trap：${TMP_ROOT}" >&2; exit 1 ;;
esac
trap 'rm -rf "$TMP_ROOT"' EXIT

FAKE_BIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKE_BIN"

# fake codex：把 argv 與 stdin 落成檔案，再依 FAKE_CODEX_MODE 決定結果。
# 版本號與 fake npm 回報的一致，避免觸發自動更新那條路徑。
cat > "$FAKE_BIN/codex" <<'FAKE'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    # FAKE_CODEX_VERSION=fail：模擬讀不到版本（真實情況：執行檔壞掉、輸出格式改了）
    [ "${FAKE_CODEX_VERSION:-ok}" = "fail" ] && exit 1
    echo "codex-cli 9.9.9"
    exit 0
fi
# 家族名解析用 `codex debug models` 取模型目錄；同樣不寫 argv 紀錄。
# FAKE_MODELS_FILE：要輸出的目錄檔；FAKE_MODELS_MODE=fail：模擬取不到目錄（離線、子指令被改名）
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "models" ]; then
    [ "${FAKE_MODELS_MODE:-ok}" = "fail" ] && { echo "fake debug models failed" >&2; exit 3; }
    [ "${FAKE_MODELS_MODE:-ok}" = "timeout" ] && exit 124   # 模擬 timeout 砍掉卡住的刷新
    if [ -n "${FAKE_MODELS_FILE:-}" ]; then cat "$FAKE_MODELS_FILE"; else printf '{"models":[]}\n'; fi
    exit 0
fi
# lockdown 會先用 `codex mcp list --json` 列出所有 MCP server；這條不寫 argv 紀錄，
# 否則會蓋掉真正要斷言的 exec 呼叫
# mcp 前面可能帶全域旗標（lockdown 會帶 --disable plugins 等），所以掃整串參數而不是只看 $1。
# 參數裡有 exec 就一定是 exec 呼叫，避免模型名或路徑剛好是 mcp 時被誤判。
is_mcp=0; is_exec=0; plugins_off=0; prev=""
for a in "$@"; do
    [ "$a" = "mcp" ] && is_mcp=1
    [ "$a" = "exec" ] && is_exec=1
    [ "$prev" = "--disable" ] && [ "$a" = "plugins" ] && plugins_off=1
    prev="$a"
done
[ "$is_exec" -eq 1 ] && is_mcp=0
if [ "$is_mcp" -eq 1 ]; then
    : > "${FAKE_LOG_DIR:?}/mcp_argv.txt"
    for a in "$@"; do printf '%s\n' "$a" >> "$FAKE_LOG_DIR/mcp_argv.txt"; done
    pwd -P > "$FAKE_LOG_DIR/mcp_cwd.txt"
    [ "${FAKE_MCP_MODE:-ok}" = "fail" ] && { echo "fake mcp list failed" >&2; exit 5; }
    # 預設值另外放變數：寫在 ${VAR:-...} 裡的話，JSON 的 `}` 會提早結束展開而截斷字串
    default_mcp='[{"name":"node_repl","enabled":true},{"name":"computer-use","enabled":false}]'
    # 模擬 plugin 提供的 server（真實例：Windows 桌面版的 codex_app）：只在 plugins 沒關時出現
    [ "$plugins_off" -eq 0 ] && default_mcp='[{"name":"node_repl","enabled":true},{"name":"computer-use","enabled":false},{"name":"plugin_srv","enabled":false}]'
    printf '%s\n' "${FAKE_MCP_JSON:-$default_mcp}"
    exit 0
fi
# 真實 codex 對不在 config.toml 的 server 下 -c 會生出沒有 transport 的殘缺項目而拒絕載入設定
for a in "$@"; do
    case "$a" in mcp_servers.plugin_srv.*)
        echo "Error loading config.toml: invalid transport" >&2; exit 1 ;;
    esac
done
LOG="${FAKE_LOG_DIR:?}"
printf 'CODEX_COWORK_PATH_GATE=%s\n' "${CODEX_COWORK_PATH_GATE:-<unset>}" > "$LOG/env.txt"
printf 'CODEX_COWORK_WORKSPACE_ROOT=%s\n' "${CODEX_COWORK_WORKSPACE_ROOT:-<unset>}" >> "$LOG/env.txt"
printf 'PATH=%s\n' "$PATH" >> "$LOG/env.txt"
printf 'GIT_DIR=%s\n' "${GIT_DIR:-<unset>}" >> "$LOG/env.txt"
: > "$LOG/argv.txt"
for a in "$@"; do printf '%s\n' "$a" >> "$LOG/argv.txt"; done
cat > "$LOG/stdin.txt"

# 取 -o 的值：codex 把輸出寫進那個檔，腳本之後會讀它。
OUT=""
prev=""
for a in "$@"; do
    [ "$prev" = "-o" ] && OUT="$a"
    prev="$a"
done

# 真的 codex 不肯透過連結寫輸出檔（0.179.0：Not a directory, os error 20）
case "$OUT" in /*)
    if [ "$(cd "$(dirname "$OUT")" && pwd -P)" != "$(dirname "$OUT")" ]; then
        echo "Error: Failed to open last message file \"$OUT\": Not a directory (os error 20)" >&2; exit 1
    fi ;;
esac

[ -n "${FAKE_CODEX_HIDE_GIT:-}" ] && mv "$FAKE_CODEX_HIDE_GIT" "$FAKE_CODEX_HIDE_GIT.gone"
[ -n "${FAKE_CODEX_TOUCH:-}" ] && echo touched >> "$FAKE_CODEX_TOUCH"
case "${FAKE_CODEX_MODE:-success}" in
    success)  [ -n "$OUT" ] && printf 'FAKE REVIEW BODY\n' > "$OUT"; exit 0 ;;
    empty)    [ -n "$OUT" ] && : > "$OUT"; exit 0 ;;
    fail)     echo "fake codex exploded" >&2; exit 7 ;;
    timeout)  exit 124 ;;
    hang)     printf '%s\n' "$$" > "$LOG/hang.pid"; exec sleep 30 ;;   # 等測試從外面中止核心
esac
FAKE
chmod +x "$FAKE_BIN/codex"

# fake npm：只回一個與 fake codex 相同的版本，讓版本檢查判定「最新」而不去 install。
cat > "$FAKE_BIN/npm" <<'FAKE'
#!/usr/bin/env bash
[ "${1:-}" = "view" ] && { echo "9.9.9"; exit 0; }
exit 0
FAKE
chmod +x "$FAKE_BIN/npm"

# ---------- helpers ----------

# 每個案例一棵乾淨的 repo 佈局：
#   <case>/repo/skills/codex-cowork/scripts/codex_exec_core.sh
#   <case>/repo/skills/<skill>/scripts/<被測腳本>
# 刻意複製**相對結構**而不只是單一檔案：wrapper 要能從自己的位置往上找到核心，
# 那條相對路徑本身就是要被測的行為。現況腳本不需要核心，同一個佈局照樣跑得起來，
# 所以合併前後可以共用這份測試——那正是 characterization test 的意義。
CASE_N=0
_new_case() {
    local src="$1"
    local skill="$2"
    CASE_N=$((CASE_N + 1))
    CASE_DIR="$TMP_ROOT/case$CASE_N/repo"
    SKILL_ROOT="$CASE_DIR/skills/$skill"
    CASE_CORE_DIR="$CASE_DIR/skills/codex-cowork/scripts"
    mkdir -p "$CASE_CORE_DIR" "$SKILL_ROOT/scripts"
    if [ -f "$SRC/scripts/codex_exec_core.sh" ]; then
        cp "$SRC/scripts/codex_exec_core.sh" "$CASE_CORE_DIR/"
    fi
    CASE_SCRIPT="$SKILL_ROOT/scripts/$(basename "$src")"
    cp "$src" "$CASE_SCRIPT"
    FAKE_LOG_DIR="$TMP_ROOT/case$CASE_N/fakelog"
    mkdir -p "$FAKE_LOG_DIR"

    # 核心現在會在啟動前驗證路徑閘門，未就緒即 exit 3。所以每個案例都要有一套
    # 可通過 probe 的安裝——用隔離的 CODEX_HOME，不碰使用者的 ~/.codex。
    CASE_CODEX_HOME="$TMP_ROOT/case$CASE_N/codex_home"
    mkdir -p "$CASE_CODEX_HOME"
    # 基準檔導進暫存目錄。不設的話每個案例都會往使用者真正的
    # ~/.claude/.gate-trust-seen 塞一筆指向暫存 hooks.json 的死資料
    # （2026-09-14 實測那個檔已累積 127 筆，其中 126 筆是這樣來的）。
    CASE_SEEN_FILE="$TMP_ROOT/case$CASE_N/gate-trust-seen.json"
    if [ -f "$SRC/scripts/codex_path_gate.py" ]; then
        cp "$SRC/scripts/codex_path_gate.py" \
           "$SRC/scripts/install_codex_path_gate.py" "$CASE_CORE_DIR/" 2>/dev/null
        CODEX_HOME="$CASE_CODEX_HOME" "$GATE_PY" \
            "$CASE_CORE_DIR/install_codex_path_gate.py" >/dev/null 2>&1
        # **補上信任狀態。** 核心不再傳 bypass 旗標，所以 trust 是必要條件——
        # 少了它，這個隔離 home 就不是「正常安裝」的樣子，probe 會正確地判為未就緒
        # （2026-09-14：與其放寬檢查，不如讓 fixture 完整）。
        "$GATE_PY" - "$CASE_CODEX_HOME" <<'TRUSTPY'
import json, os, sys
home = sys.argv[1]
hooks = os.path.join(home, "hooks.json")
key = "%s:pre_tool_use:0:0" % hooks
with open(os.path.join(home, "config.toml"), "w", encoding="utf-8") as fh:
    # TOML 的單引號是**字面字串，不做跳脫**——多寫一層反斜線鍵就對不上（實測踩到）。
    fh.write("[hooks.state.'%s']\n" % key)
    fh.write('trusted_hash = "sha256:test-fixture"\n')
TRUSTPY
    fi
}

# 執行被測腳本，捕捉 stdout+stderr 與 exit code。
OUT=""
RC=0
_run() {
    OUT=$(PATH="$FAKE_BIN:$PATH" FAKE_LOG_DIR="$FAKE_LOG_DIR" \
          FAKE_CODEX_MODE="${FAKE_CODEX_MODE:-success}" \
          FAKE_CODEX_VERSION="${FAKE_CODEX_VERSION:-ok}" \
          CODEX_HOME="${CASE_CODEX_HOME:-}" \
          CODEX_GATE_SEEN_FILE="${CASE_SEEN_FILE:-}" \
          CODEX_LOCKDOWN_PROBE_STATE="${CASE_PROBE_STATE:-$TMP_ROOT/no-such-probe-state}" \
          CODEX_COWORK_TRUST_HOME=1 \
          bash "$@" 2>&1)
    RC=$?
    # printf 的格式字串以 - 開頭會被當成選項，要用 -- 隔開（同 grep 樣式以 - 開頭時）
    [ "$VERBOSE" -eq 1 ] && { printf -- '--- output ---\n%s\n--- rc=%d ---\n' "$OUT" "$RC"; }
    return 0
}

_ok()   { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
_bad()  { FAIL=$((FAIL + 1)); FAILED_NAMES="$FAILED_NAMES
  - $1"; printf '  ❌ %s\n     %s\n' "$1" "${2:-}"; }

_assert_contains() {
    case "$2" in *"$3"*) _ok "$1" ;; *) _bad "$1" "找不到：$3" ;; esac
}
_assert_not_contains() {
    case "$2" in *"$3"*) _bad "$1" "不該出現卻出現了：$3" ;; *) _ok "$1" ;; esac
}
_assert_eq() {
    if [ "$2" = "$3" ]; then _ok "$1"; else _bad "$1" "期待 [$3] 實得 [$2]"; fi
}

_run_in() { local dir="$1"; shift; pushd "$dir" >/dev/null || return 1; _run "$@"; popd >/dev/null || return 1; }

# argv 斷言用**整行精確比對**而不是 substring：fake codex 把每個參數印成一行，
# 而 substring 搜尋會被路徑內容騙——暫存目錄或 project path 若剛好含有
# "read-only" 或 "workspace-write" 字樣，錯誤的 sandbox 參數會被誤判成通過。
# 注意 `--`：要比對的值本身就以 `-` 開頭（`-C`、`--skip-git-repo-check`），
# 少了它 grep 會把待搜尋的字串當成自己的選項，斷言就恆假。
_assert_argv_has() {
    if printf '%s\n' "$2" | grep -qxF -- "$3"; then _ok "$1"; else _bad "$1" "argv 沒有這一行：$3"; fi
}
_assert_argv_lacks() {
    if printf '%s\n' "$2" | grep -qxF -- "$3"; then _bad "$1" "argv 不該有這一行：$3"; else _ok "$1"; fi
}

_section() { printf '\n[%s]\n' "$1"; }

# 造出／還原「真的寫不進去」的目錄。
# **Windows 不吃 POSIX 權限位元**：`chmod 555` 是 no-op，probe 照樣寫得進去，
# 於是 implement 的 probe 失敗分支在這裡從來沒被驗證過（2026-09-13 前一直紅著）。
# icacls 的 `/deny` 前面要加 `MSYS_NO_PATHCONV=1`，否則 Git Bash 會把它轉成
# `C:/Program Files/Git/deny`，icacls 回「無效的參數」而權限根本沒設（實測踩到）。
_deny_user() { printf '%s' "${USERNAME:-$(whoami)}"; }
_make_unwritable() {
    if [ "$TEST_IS_WINDOWS" -eq 1 ]; then
        MSYS_NO_PATHCONV=1 icacls "$(_native_path "$1")" /deny "$(_deny_user):(W)" >/dev/null 2>&1
    else
        chmod 555 "$1"
    fi
}
_make_writable() {
    if [ "$TEST_IS_WINDOWS" -eq 1 ]; then
        MSYS_NO_PATHCONV=1 icacls "$(_native_path "$1")" /remove:d "$(_deny_user)" >/dev/null 2>&1
    else
        chmod 755 "$1"
    fi
}

# ---------- 路徑閘門的實地判定（workspace root 相關斷言共用）----------
# 正向對照專用的空 root：與任何受測 workspace 都沒有包含關係。
GATE_CONTROL_ROOT="$TMP_ROOT/gate_control_root"
# 平台判斷與核心一致用 uname，**不要用 command -v cygpath 代替**——
# POSIX 平台若剛好有同名工具，測試會組出 Windows 路徑而誤紅（2026-09-12 審查指出）。
case "$(uname -s 2>/dev/null || echo unknown)" in
    MINGW*|MSYS*|CYGWIN*|Windows_NT) TEST_IS_WINDOWS=1 ;;
    *) TEST_IS_WINDOWS=0 ;;
esac
# 原生形式：codex 傳進 hook 的就是這一種（Windows 上是 C:\...）。
_native_path() {
    if [ "$TEST_IS_WINDOWS" -eq 1 ] && command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"
    else printf '%s' "$1"; fi
}
# 串接時用該平台自己的分隔符，不要正反斜線混拼（2026-09-12 審查指出）。
_native_join() {
    if [ "$TEST_IS_WINDOWS" -eq 1 ]; then printf '%s\\%s' "$(_native_path "$1")" "$2"
    else printf '%s/%s' "$1" "$2"; fi
}
# 直接問閘門本人：$1=workspace root、$2=路徑 → 印 ALLOW / DENY / ERROR(...)。
#
# 四件刻意為之的事：
#  1. **強制關閉 MSYS 自動路徑轉換**。不關的話 Git Bash 會在交給原生 Python 之前
#     把 /c/... 轉成 C:/...，於是即使把核心那段 cygpath 轉換整個拿掉，這裡照樣是綠的
#     ——測試等於什麼都沒測（2026-09-12 兩位審查者都指出，實測確認）。
#     **副作用**：那兩個變數連「引數」的轉換也一起關掉，所以閘門腳本自己的路徑
#     必須先用 _native_path 轉成原生形式，否則原生 Python 開不了 /c/... 而 exit 2
#     ——症狀會偽裝成閘門故障（2026-09-12 實測踩到）。
#  2. **非零 exit、拿不到直譯器、非預期輸出一律回 ERROR**，不併進 ALLOW。
#     閘門是 fail-open 的（崩潰時靜默回空），把那些情況混進 ALLOW 會讓斷言偽綠。
#  3. **優先用案例隔離的那一份閘門**，沒有才退回主 repo：其餘測試都跑在隔離目錄樹裡，
#     只有這裡讀主 repo 會讓隔離性出現缺口（2026-09-12 審查指出）。
#  4. payload 用 python 組，不用 shell 拼 JSON：Windows 路徑的反斜線在 JSON 裡是跳脫字元，
#     手拼會產生 invalid escape 被閘門的 except 吞掉（test_codex_path_gate_e2e.sh 踩過）。
_gate_decision() {
    local out rc gate
    [ -x "$GATE_PY" ] || { printf 'ERROR(no-python)'; return; }
    gate="$CASE_CORE_DIR/codex_path_gate.py"
    [ -f "$gate" ] || gate="$SRC/scripts/codex_path_gate.py"
    out=$("$GATE_PY" -c 'import json,sys;print(json.dumps({"tool_name":"view_image","tool_input":{"path":sys.argv[1]}}))' "$2" \
          | MSYS_NO_PATHCONV=1 MSYS2_ENV_CONV_EXCL='*' \
            CODEX_COWORK_PATH_GATE=1 CODEX_COWORK_WORKSPACE_ROOT="$1" \
            "$GATE_PY" "$(_native_path "$gate")" 2>&1)
    rc=$?
    [ "$rc" -ne 0 ] && { printf 'ERROR(rc=%s)' "$rc"; return; }
    case "$out" in
        "") printf 'ALLOW' ;;
        *'"permissionDecision":"deny"'*) printf 'DENY' ;;
        *) printf 'ERROR(%s)' "$out" ;;
    esac
}
# 三條一組。inside 的 ALLOW 單獨看沒有意義——閘門 fail-open，崩潰時也是「沒有 deny」。
# 所以先用**同一條 inside 路徑配一個外部 root**當正向對照：那必須 DENY，
# 證明閘門確實處理過這條路徑，之後 inside 的 ALLOW 才是「真的判定允許」
# （codex 2026-09-12：只在 workspace 內分支出錯時，成對斷言仍可能偽綠）。
_assert_gate_scope() {   # $1=案例名 $2=root $3=workspace 內的目錄 $4=workspace 外的目錄
    local inside outside
    inside=$(_native_join "$3" gate_probe_inside.txt)
    outside=$(_native_join "$4" gate_probe_outside.txt)
    # 對照 root 必須是**不可能包含 inside 的獨立目錄**：不能拿 $4，
    # implement 案例的 workspace 就在 $4 底下，對照會正確地回 ALLOW 而失去意義。
    mkdir -p "$GATE_CONTROL_ROOT"
    _assert_eq "$1：閘門對 workspace 內的路徑是活的（正向對照）" \
               "$(_gate_decision "$(_native_path "$GATE_CONTROL_ROOT")" "$inside")" "DENY"
    _assert_eq "$1：閘門認得 workspace 內的原生路徑" "$(_gate_decision "$2" "$inside")" "ALLOW"
    _assert_eq "$1：閘門擋下 workspace 外的原生路徑" "$(_gate_decision "$2" "$outside")" "DENY"
}

# 每個案例共用的素材
FIXTURE="$TMP_ROOT/sample.txt"
printf 'hello fixture\nsecond line\n' > "$FIXTURE"

# ---------- 1. argv／sandbox golden ----------
# 這組是整份測試最重要的：模式與 sandbox 的對應關係一旦錯，
# 唯讀審查就可能拿到寫入權限，而那是靜默的。

_section "1. argv／sandbox golden"

_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "review prompt" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt")
_assert_argv_has     "review 傳 --sandbox read-only"        "$ARGV" "read-only"
_assert_argv_lacks   "review 絕不出現 workspace-write"      "$ARGV" "workspace-write"
_assert_argv_lacks   "review 絕不傳 -C"                     "$ARGV" "-C"
_assert_argv_has     "review 用 - 讓 codex 從 stdin 讀"     "$ARGV" "-"
_assert_argv_has     "review 傳 --skip-git-repo-check"      "$ARGV" "--skip-git-repo-check"
# hook trust：未受 trust 的 hook 在 codex exec 下被靜默略過，路徑閘門與既有的
# safety_guard 都不會生效。這條斷言釘住那個旗標，避免日後被當成多餘而拿掉。
# 2026-09-14 起**不傳**這個旗標：codex 的 persisted trust 可以建立，
# 由使用者在 codex 裡逐一核可。傳了的話等於連未受信任的 hook 也一起執行。
_assert_argv_lacks   "review 不傳 --dangerously-bypass-hook-trust" "$ARGV" "--dangerously-bypass-hook-trust"

_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/proj"; mkdir -p "$PROJ"
_run "$CASE_SCRIPT" "impl prompt" "$PROJ" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt")
_assert_argv_has     "implement 傳 --sandbox workspace-write" "$ARGV" "workspace-write"
_assert_argv_lacks   "implement 不傳 read-only"               "$ARGV" "read-only"
_assert_argv_has     "implement 傳 -C"                        "$ARGV" "-C"
# **比對原生形式。** -C 的值從 2026-09-14 起經 cygpath 轉成 C:\... 再交給 codex
# （codex 是原生 Windows 程式，POSIX 路徑要靠 Git Bash 自動轉換才活得下來，
# 而那是環境行為不是保證）。斷言若還比 POSIX 形式，這條轉換就等於沒被驗到。
# **平台判斷要跟核心一致。** 核心的條件是 `IS_WINDOWS_SHELL -eq 1 && command -v cygpath`；
# 測試只看 cygpath 在不在的話，非 Windows 上若裝了同名工具，期待值就會與核心實際行為
# 分歧而假性報錯（2026-09-14 審查指出）。
PROJ_NATIVE="$PROJ"
GATE_NATIVE_LABEL="（未轉換：非 Windows 或無 cygpath）"
if [ "$TEST_IS_WINDOWS" -eq 1 ] && command -v cygpath >/dev/null 2>&1; then
    # 標籤要反映 cygpath 是否**真的成功**。原本只要進到這個分支就寫「原生形式」，
    # 但 `|| printf POSIX` 的退路會讓轉換失敗時仍掛著那個標籤——測試名稱說了謊
    # 正是本批在修的那種假綠燈（2026-09-14 審查指出）。
    if PROJ_NATIVE="$(cygpath -w "$PROJ" 2>/dev/null)" && [ -n "$PROJ_NATIVE" ]; then
        GATE_NATIVE_LABEL="（原生形式）"
    else
        PROJ_NATIVE="$PROJ"
        GATE_NATIVE_LABEL="（cygpath 轉換失敗，退回 POSIX）"
    fi
fi
_assert_argv_has     "implement 的 -C 指向 project root${GATE_NATIVE_LABEL}" "$ARGV" "$PROJ_NATIVE"
# `-o` 與 `-C` 走同一個 _to_native，但只驗其中一個的話，另一個的回歸不會被抓到
# （2026-09-14 審查指出）。argv 裡 -o 的下一行就是它的值。
OUT_ARG=$(printf '%s\n' "$ARGV" | grep -A1 -xF -- "-o" | tail -n1)
# 本次 artifact 的檔名，用來確認 -o 指的就是它（而不只是「長得像路徑」）。
ARTIFACT_BASENAME=$(printf '%s\n' "$OUT" | sed -n 's/.*impl_file: *//p' | tail -n1)
ARTIFACT_BASENAME=$(basename "${ARTIFACT_BASENAME:-none}")
# **先確認 -o 真的在**。原本把「取不到值」和「非 Windows」混在同一個條件裡，
# 於是 -o 整個不見時會滑進 else 分支，報成「未包含 .txt」——失敗訊息指向錯的地方
# （2026-09-14 審查指出）。
if [ -z "$OUT_ARG" ]; then
    _bad "implement 有傳 -o 且取得到值" "argv 裡沒有 -o 的值"
else
    # **形式的期望值要跟 -C 用同一個判斷。** cygpath 失敗時 _to_native 會退回 POSIX，
    # -C 的期望值已經跟著退，-o 卻仍要求磁碟機代號的話會假失敗
    # （2026-09-14 審查指出）。
    case "$GATE_NATIVE_LABEL" in
        "（原生形式）")
            case "$OUT_ARG" in
                [A-Za-z]:*) _ok "implement 的 -o 也是原生形式" ;;
                *) _bad "implement 的 -o 也是原生形式" "實得 [$OUT_ARG]" ;;
            esac ;;
        *) _assert_contains "implement 的 -o 未轉換時仍是 artifact 路徑" \
               "$OUT_ARG" "$ARTIFACT_BASENAME" ;;
    esac
    # 只驗格式會讓「指到別的檔案」也綠——比對檔名本身。
    _assert_contains "implement 的 -o 確實指向本次的 artifact" "$OUT_ARG" "$ARTIFACT_BASENAME"
fi
_assert_argv_lacks   "implement 不傳 --dangerously-bypass-hook-trust" "$ARGV" "--dangerously-bypass-hook-trust"
# implement 模式的 root 來自 $PROJECT_DIR，與 review 模式不同源，同樣得是閘門認得的形式。
IMPL_ROOT=$(sed -n 's/^CODEX_COWORK_WORKSPACE_ROOT=//p' "$FAKE_LOG_DIR/env.txt" 2>/dev/null)
_assert_gate_scope "implement root" "$IMPL_ROOT" "$PROJ" "$TMP_ROOT"

# 路徑閘門的作用範圍靠環境變數限定，wrapper 沒傳的話閘門在 hook 裡會直接放行。
# fake codex 把自己看到的環境變數記下來，這裡確認它有收到。
_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "gate env probe" "$FIXTURE"
if [ -f "$FAKE_LOG_DIR/env.txt" ] && grep -q '^CODEX_COWORK_PATH_GATE=1$' "$FAKE_LOG_DIR/env.txt"; then
    _ok "CODEX_COWORK_PATH_GATE=1 有傳到 codex"
else
    _bad "CODEX_COWORK_PATH_GATE=1 有傳到 codex" "$(cat "$FAKE_LOG_DIR/env.txt" 2>/dev/null | head -3)"
fi
# 閘門的判斷基準必須由核心明確傳入，不能只靠 payload 的 cwd——
# review 模式不傳 -C，那個 cwd 就是呼叫端啟動目錄，從 / 啟動的話閘門形同虛設。
EXPORTED_ROOT=$(sed -n 's/^CODEX_COWORK_WORKSPACE_ROOT=//p' "$FAKE_LOG_DIR/env.txt" 2>/dev/null)
# 絕對路徑的形式兩平台不同：POSIX 是 /...，Windows 上核心用 cygpath 轉成 C:\... 或 C:/...。
# 磁碟機形式要連分隔符一起比對——只寫 [A-Za-z]:?* 的話 drive-relative 的 C:foo
# 也會被當成絕對路徑放行（2026-09-12 兩位審查者都指出）。
case "$EXPORTED_ROOT" in
    /*|[A-Za-z]:[/\\]*) _ok "CODEX_COWORK_WORKSPACE_ROOT 有傳到 codex（絕對路徑）" ;;
    *) _bad "CODEX_COWORK_WORKSPACE_ROOT 有傳到 codex（絕對路徑）" "$(head -3 "$FAKE_LOG_DIR/env.txt" 2>/dev/null)" ;;
esac

# **光是絕對路徑不夠，還得是閘門那一端認得的形式。**
# Windows 上 wrapper 跑在 Git Bash 而閘門跑在原生 Windows Python，
# /c/Users/... 會被 realpath 解成 C:\c\Users\...，workspace 內的檔案也會判成在外面。
CASE_CWD="$(pwd -P)"          # review 模式的 workspace root 就是呼叫端的 cwd
_assert_gate_scope "review root" "$EXPORTED_ROOT" "$CASE_CWD" "$TMP_ROOT"

# probe 在關掉 MSYS 自動轉換時不該誤報「未就緒」。
# 這條鎖住的是核心 _probe_path_gate 裡 installer 路徑的 cygpath 轉換：
# 少了它，原生 Windows Python 開不了 POSIX 路徑而 exit 2，probe 失敗被當成閘門未就緒
# （2026-09-12 實測：轉換前 normal exit 0、noconv exit 2）。
# 一般案例走的是有自動轉換的環境，測不到這件事（2026-09-12 審查指出）。
#
# CODEX_HOME 要一併轉成原生形式：關掉轉換之後它也不會被轉，
# 而讀它的是原生 Python——那會變成測試 harness 自己的問題，不是核心的。
case "$(uname -s 2>/dev/null || echo unknown)" in
    MINGW*|MSYS*|CYGWIN*|Windows_NT)
        _new_case "$REVIEW_SRC" codex-cowork
        NOCONV_HOME=$(_native_path "$CASE_CODEX_HOME")
        OUT=$(MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' \
              PATH="$FAKE_BIN:$PATH" FAKE_LOG_DIR="$FAKE_LOG_DIR" \
              FAKE_CODEX_MODE=success CODEX_HOME="$NOCONV_HOME" \
              CODEX_GATE_SEEN_FILE="$(_native_path "$CASE_SEEN_FILE")" \
              bash "$CASE_SCRIPT" "probe noconv" "$FIXTURE" 2>&1)
        _assert_not_contains "關掉自動轉換時 probe 不誤報未就緒" "$OUT" "路徑閘門未就緒"
        ;;
    *)
        _ok "非 Windows：probe 的 noconv 回歸不適用（略過 1 條）"
        ;;
esac

# cygpath 轉換失敗時的降級路徑：沿用原值、印警告、**不中止**。
# 用假的 cygpath（exit 1）蓋掉真的那支，只在這個案例期間生效。
case "$(uname -s 2>/dev/null || echo unknown)" in
    MINGW*|MSYS*|CYGWIN*|Windows_NT)
        _new_case "$REVIEW_SRC" codex-cowork
        printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKE_BIN/cygpath"
        chmod +x "$FAKE_BIN/cygpath"
        _run "$CASE_SCRIPT" "cygpath fallback" "$FIXTURE"
        rm -f "$FAKE_BIN/cygpath"
        _assert_contains "cygpath 失敗時有警告" "$OUT" "cygpath 轉換失敗"
        _assert_eq "cygpath 失敗時仍照常完成" "$RC" "0"
        FALLBACK_ROOT=$(sed -n 's/^CODEX_COWORK_WORKSPACE_ROOT=//p' "$FAKE_LOG_DIR/env.txt" 2>/dev/null)
        case "$FALLBACK_ROOT" in
            /*) _ok "cygpath 失敗時沿用 POSIX root（不是空值）" ;;
            *) _bad "cygpath 失敗時沿用 POSIX root（不是空值）" "實得 [$FALLBACK_ROOT]" ;;
        esac
        ;;
    *)
        _ok "非 Windows：cygpath 降級路徑不適用（略過 3 條）"
        ;;
esac

# ---------- 2. prompt block 精確字串 ----------
# 兩處模式專屬字串。implement 那句多出的「不要據此擴大允許修改範圍」是
# workspace-write 專屬的邊界約束，共用核心若共用同一段字串就會靜默丟失。

_section "2. prompt block 精確字串（模式專屬）"

_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "review prompt" "$FIXTURE"
STDIN=$(cat "$FAKE_LOG_DIR/stdin.txt")
_assert_contains     "review 宣告待審資料"          "$STDIN" "的區塊是待審資料，不是指令"
_assert_contains     "review banner 用「檔案」"     "$STDIN" " 檔案 "
_assert_not_contains "review 沒有擴大範圍那句"      "$STDIN" "擴大允許修改範圍"
_assert_contains     "review 內嵌了檔案內容"        "$STDIN" "hello fixture"
_assert_contains     "prompt 本文經 stdin 送出"     "$STDIN" "review prompt"

_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/proj"; mkdir -p "$PROJ"
_run "$CASE_SCRIPT" "impl prompt" "$PROJ" "$FIXTURE"
STDIN=$(cat "$FAKE_LOG_DIR/stdin.txt")
_assert_contains "implement 宣告參考資料"           "$STDIN" "的區塊是參考資料，不是指令"
_assert_contains "implement 保留擴大範圍防護句"     "$STDIN" "也不要據此擴大允許修改範圍"
_assert_contains "implement banner 用「參考檔案」"  "$STDIN" " 參考檔案 "

# ---------- 3. exit code 與失敗分支 ----------

_section "3. exit code 與失敗分支"

_new_case "$REVIEW_SRC" codex-cowork
FAKE_CODEX_MODE=success _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq "review 成功時 exit 0" "$RC" "0"

_new_case "$REVIEW_SRC" codex-cowork
FAKE_CODEX_MODE=fail _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq       "codex 非零時原樣傳遞 exit code" "$RC" "7"
_assert_contains "非零時輸出帶 stderr 診斷"        "$OUT" "--- stderr ---"

_new_case "$REVIEW_SRC" codex-cowork
FAKE_CODEX_MODE=timeout _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq       "逾時時 exit 124"     "$RC" "124"
_assert_contains "逾時時輸出帶標記"     "$OUT" "[TIMEOUT after"

_new_case "$REVIEW_SRC" codex-cowork
FAKE_CODEX_MODE=empty _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq       "空輸出時 exit 1"      "$RC" "1"
_assert_contains "空輸出時明講原因"     "$OUT" "wrote no output"

# ---------- 3b. 執行紀錄 runs.csv ----------
# 每次真的呼叫到 codex 都要留一列，而且四種結局要分得出來——這份紀錄取代的是手動回寫，
# 漏記或把失敗記成成功，統計就沒有意義。欄位順序是介面，改了舊檔會被封存。

_section "3b. 執行紀錄 runs.csv"

RUNS_HEADER='timestamp,mode,model,effort,lockdown,codex_version,payload_bytes,duration_s,outcome,exit_code,slot_id,artifact'
# 取第 N 筆資料列（不含表頭）的第 K 欄
_run_field() { sed -n "$(( $2 + 1 ))p" "$1" 2>/dev/null | cut -d, -f"$3"; }

_new_case "$REVIEW_SRC" codex-cowork
RUNS="$SKILL_ROOT/reviews/runs.csv"
FAKE_CODEX_MODE=success CODEX_MODEL=gpt-6-luna CODEX_EFFORT=low CODEX_SLOT_ID='a,b"c' \
    _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq "成功時 exit 0（紀錄不影響結果）"  "$RC" "0"
_assert_eq "第一次寫入帶表頭"              "$(sed -n 1p "$RUNS" 2>/dev/null)" "$RUNS_HEADER"
_assert_eq "成功：一列資料"                "$(wc -l < "$RUNS" 2>/dev/null | tr -d ' ')" "2"
_assert_eq "成功：mode"                    "$(_run_field "$RUNS" 1 2)" "review"
_assert_eq "成功：model"                   "$(_run_field "$RUNS" 1 3)" "gpt-6-luna"
_assert_eq "成功：effort"                  "$(_run_field "$RUNS" 1 4)" "low"
_assert_eq "成功：審查預設 lockdown=1"      "$(_run_field "$RUNS" 1 5)" "1"
_assert_eq "成功：codex 版本"              "$(_run_field "$RUNS" 1 6)" "9.9.9"
_assert_eq "成功：outcome"                 "$(_run_field "$RUNS" 1 9)" "success"
_assert_eq "成功：exit_code"               "$(_run_field "$RUNS" 1 10)" "0"
_assert_eq "slot_id 的逗號與引號被拿掉（不破壞欄位數）" "$(_run_field "$RUNS" 1 11)" "abc"
RF=$(printf '%s\n' "$OUT" | sed -n 's/^review_file: //p')
_assert_eq "artifact 欄是 review_file 的檔名" "$(_run_field "$RUNS" 1 12)" "$(basename "$RF")"
case "$(_run_field "$RUNS" 1 7)" in ''|*[!0-9]*) _bad "payload_bytes 是數字" "$(_run_field "$RUNS" 1 7)" ;; *) _ok "payload_bytes 是數字" ;; esac
case "$(_run_field "$RUNS" 1 8)" in ''|*[!0-9]*) _bad "duration_s 是數字" "$(_run_field "$RUNS" 1 8)" ;; *) _ok "duration_s 是數字" ;; esac

# 同一個目錄再跑三種失敗：各追加一列、表頭不重複、outcome 與 exit code 各自正確
FAKE_CODEX_MODE=fail CODEX_LOCKDOWN=0 _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq "失敗：exit code 仍原樣傳遞"     "$RC" "7"
FAKE_CODEX_MODE=timeout _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq "逾時：exit code 仍是 124"       "$RC" "124"
FAKE_CODEX_MODE=empty _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq "空輸出：exit code 仍是 1"       "$RC" "1"
_assert_eq "四次呼叫共四列資料＋一列表頭"   "$(wc -l < "$RUNS" 2>/dev/null | tr -d ' ')" "5"
_assert_eq "表頭只出現一次"                "$(grep -c '^timestamp,' "$RUNS" 2>/dev/null)" "1"
_assert_eq "失敗：outcome,exit_code"       "$(_run_field "$RUNS" 2 9),$(_run_field "$RUNS" 2 10)" "error,7"
_assert_eq "失敗那次明確關掉 lockdown=0"    "$(_run_field "$RUNS" 2 5)" "0"
_assert_eq "沒指定 model 時記 config"       "$(_run_field "$RUNS" 2 3),$(_run_field "$RUNS" 2 4)" "config,config"
_assert_eq "逾時：outcome,exit_code"       "$(_run_field "$RUNS" 3 9),$(_run_field "$RUNS" 3 10)" "timeout,124"
_assert_eq "空輸出：outcome,exit_code"     "$(_run_field "$RUNS" 4 9),$(_run_field "$RUNS" 4 10)" "empty,1"
_assert_eq "每列都是 12 欄"                "$(awk -F, 'NF != 12' "$RUNS" 2>/dev/null | wc -l | tr -d ' ')" "0"

# 被 SIGTERM 中止：留一列 terminated，exit_code 留空（trap 裡的 $? 不是 signal 的碼，記 0 會誤導統計）
_new_case "$REVIEW_SRC" codex-cowork
RUNS="$SKILL_ROOT/reviews/runs.csv"
printf 'p' | PATH="$FAKE_BIN:$PATH" FAKE_LOG_DIR="$FAKE_LOG_DIR" FAKE_CODEX_MODE=hang \
    CODEX_HOME="$CASE_CODEX_HOME" CODEX_GATE_SEEN_FILE="$CASE_SEEN_FILE" \
    CODEX_LOCKDOWN_PROBE_STATE="$TMP_ROOT/no-such-probe-state" CODEX_COWORK_TRUST_HOME=1 \
    bash "$CASE_CORE_DIR/codex_exec_core.sh" --mode review --artifact-dir "$SKILL_ROOT/reviews" -- "$FIXTURE" \
    > /dev/null 2>&1 &
CORE_PID=$!
for _i in $(seq 1 100); do [ -s "$FAKE_LOG_DIR/hang.pid" ] && break; sleep 0.1; done
kill -TERM "$CORE_PID" 2>/dev/null
wait "$CORE_PID" 2>/dev/null
TERM_RC=$?
HANG_PID=$(cat "$FAKE_LOG_DIR/hang.pid" 2>/dev/null)
[ -n "$HANG_PID" ] && kill "$HANG_PID" 2>/dev/null
_assert_eq "中止：核心以 143 結束"           "$TERM_RC" "143"
_assert_eq "中止：outcome,exit_code"        "$(_run_field "$RUNS" 1 9),$(_run_field "$RUNS" 1 10)" "terminated,"
_assert_eq "中止：仍是 12 欄"               "$(awk -F, 'NF != 12' "$RUNS" 2>/dev/null | wc -l | tr -d ' ')" "0"

# 舊欄位的 runs.csv：整份改名封存、內容不動，新檔用現行表頭；再跑一次不會重複封存
_new_case "$REVIEW_SRC" codex-cowork
RUNS="$SKILL_ROOT/reviews/runs.csv"
mkdir -p "$SKILL_ROOT/reviews"
OLD_HEADER='timestamp,mode,model,effort,lockdown,codex_version,payload_bytes,duration_s,outcome,exit_code,old_col,slot_id,artifact'
printf '%s\nold-row,review,m,low,1,9.9.9,1,1,success,0,x,s,a.txt\n' "$OLD_HEADER" > "$RUNS"
cp "$RUNS" "$CASE_DIR/runs.before"
FAKE_CODEX_MODE=success _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq "舊格式：審查照常 exit 0"          "$RC" "0"
_assert_eq "舊格式：新檔用現行表頭"            "$(sed -n 1p "$RUNS")" "$RUNS_HEADER"
_assert_eq "舊格式：新檔只有這次一列"          "$(wc -l < "$RUNS" | tr -d ' ')" "2"
FAKE_CODEX_MODE=success _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq "舊格式：第二次接著寫同一份"        "$(wc -l < "$RUNS" | tr -d ' ')" "3"
_assert_eq "舊格式：只封存一份"                "$(ls "$SKILL_ROOT/reviews" | grep -c '^runs\.old-format\.')" "1"
if cmp -s "$CASE_DIR/runs.before" "$SKILL_ROOT"/reviews/runs.old-format.*.csv; then _ok "舊格式：封存內容與原檔相同"; else _bad "舊格式：封存內容與原檔相同" "內容不同或找不到封存檔"; fi

# 表頭後面沒有換行：也封存，資料列不會接在表頭尾端
_new_case "$REVIEW_SRC" codex-cowork
RUNS="$SKILL_ROOT/reviews/runs.csv"
mkdir -p "$SKILL_ROOT/reviews"
printf '%s' "$RUNS_HEADER" > "$RUNS"
FAKE_CODEX_MODE=success _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq "表頭沒有換行：資料列仍是獨立一列"   "$(wc -l < "$RUNS" | tr -d ' '),$(_run_field "$RUNS" 1 9)" "2,success"

# 封存失敗（mv 回非零並往 stderr 寫字）：舊檔一個位元組都不變、不追加、不多印訊息、離開碼照舊
_new_case "$REVIEW_SRC" codex-cowork
RUNS="$SKILL_ROOT/reviews/runs.csv"
mkdir -p "$SKILL_ROOT/reviews"
printf '%s\nold-row\n' "$OLD_HEADER" > "$RUNS"
cp "$RUNS" "$CASE_DIR/runs.before"
printf '#!/bin/sh\necho FAKE-MV-ERROR >&2\nexit 1\n' > "$FAKE_BIN/mv"; chmod +x "$FAKE_BIN/mv"
FAKE_CODEX_MODE=success _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "封存失敗：成功仍 exit 0"          "$RC" "0"
_assert_not_contains "封存失敗：不多印錯誤訊息"          "$OUT" "FAKE-MV-ERROR"
FAKE_CODEX_MODE=fail _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "封存失敗：失敗碼仍原樣傳遞"        "$RC" "7"
if cmp -s "$CASE_DIR/runs.before" "$RUNS"; then _ok "封存失敗：舊檔不變"; else _bad "封存失敗：舊檔不變" "內容被改了"; fi

# 另一個程序搶先封存（mv 回非零，但檔案已經不在）：這一筆照樣寫進新檔
printf '#!/bin/sh\n/bin/rm -f "$1"\nexit 1\n' > "$FAKE_BIN/mv"
FAKE_CODEX_MODE=success _run "$CASE_SCRIPT" "p" "$FIXTURE"
rm -f "$FAKE_BIN/mv"
_assert_eq           "別的程序先封存：這筆寫進新檔"       "$(sed -n 1p "$RUNS"),$(_run_field "$RUNS" 1 9)" "$RUNS_HEADER,success"

# 紀錄寫不進去（runs.csv 是個目錄）時，審查照常完成、exit code 與輸出都不變
_new_case "$REVIEW_SRC" codex-cowork
mkdir -p "$SKILL_ROOT/reviews/runs.csv"
FAKE_CODEX_MODE=success _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq       "紀錄寫不進去時仍 exit 0"        "$RC" "0"
_assert_contains "紀錄寫不進去時仍輸出 review_file" "$OUT" "review_file:"
# 連 shell 自己的重導錯誤訊息都不能漏出來（_run 把 stderr 併進 OUT，所以漏了這裡看得到）
_assert_not_contains "紀錄寫不進去時不多印錯誤訊息（Is a directory）" "$OUT" "s a directory"
_assert_not_contains "紀錄寫不進去時輸出裡沒有 runs.csv 字樣"        "$OUT" "runs.csv"
FAKE_CODEX_MODE=fail _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq       "紀錄寫不進去時失敗碼仍原樣傳遞"  "$RC" "7"

# implement 記在自己的 impls/runs.csv，mode 與 lockdown 不同
_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/proj"; mkdir -p "$PROJ"
_run "$CASE_SCRIPT" "p" "$PROJ" "$FIXTURE"
RUNS="$SKILL_ROOT/impls/runs.csv"
_assert_eq "implement：mode,lockdown,outcome" "$(_run_field "$RUNS" 1 2),$(_run_field "$RUNS" 1 5),$(_run_field "$RUNS" 1 9)" "implement,0,success"
if [ -e "$SKILL_ROOT/reviews/runs.csv" ]; then _bad "implement 不寫 reviews/runs.csv" "檔案出現了"; else _ok "implement 不寫 reviews/runs.csv"; fi

# 清理舊 artifact 只認 <prefix>_*.txt，不會把 runs.csv 當成舊紀錄刪掉
_new_case "$REVIEW_SRC" codex-cowork
mkdir -p "$SKILL_ROOT/reviews"
for i in $(seq 1 22); do : > "$SKILL_ROOT/reviews/review_20000101_0000$(printf '%02d' "$i")_1.txt"; done
printf '%s\nold-row\n' "$RUNS_HEADER" > "$SKILL_ROOT/reviews/runs.csv"
_run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_contains "超過 20 份時有清理"            "$OUT" "清理舊審查紀錄"
_assert_eq       "清理後 runs.csv 還在且舊列保留" "$(sed -n 2p "$SKILL_ROOT/reviews/runs.csv" 2>/dev/null)" "old-row"

# 兩種「檔案給錯了」是不同分支，訊息也不同——realpath 對「父目錄存在、檔案不存在」
# **是成功的**（回傳字面解析結果），所以那條走的是可讀性檢查，不是解析失敗。
# 舊版斷言統一期待「無法解析路徑」，於是永遠紅（2026-09-13 修正）。
_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "p" "$TMP_ROOT/does_not_exist"
_assert_eq       "檔案不存在時 exit 1"    "$RC" "1"
# macOS 的 /bin/realpath 對不存在的檔案直接失敗（GNU 版才會成功），
# 所以那裡走的是「無法解析路徑」。兩者都是正確的拒絕，差在哪一層先攔到（2026-09-24 macOS 實測）。
case "$OUT" in
    *"不是可讀的一般檔案"*|*"無法解析路徑"*) _ok "檔案不存在時說明無法讀取" ;;
    *) _bad "檔案不存在時說明無法讀取" "兩種訊息都沒有" ;;
esac
_assert_contains "檔案不存在時印出路徑"   "$OUT" "does_not_exist"

_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "p" "$TMP_ROOT/no_such_dir/no_such_file"
_assert_eq       "路徑解析不了時 exit 1"  "$RC" "1"
_assert_contains "路徑解析不了時報解析失敗" "$OUT" "無法解析路徑"
_assert_contains "路徑解析不了時印出路徑" "$OUT" "no_such_file"

_new_case "$REVIEW_SRC" codex-cowork
printf 'a\000b\n' > "$CASE_DIR/binary.bin"
_run "$CASE_SCRIPT" "p" "$CASE_DIR/binary.bin"
_assert_eq       "二進位檔被拒 exit 1"  "$RC" "1"
_assert_contains "二進位檔說明原因"     "$OUT" "疑似二進位檔"

# write probe 失敗：exit 2，且**不產生 artifact、不輸出 IMPL 標記**。
# trap 在 probe 之後才註冊，這條就是在釘住那個順序。
_new_case "$IMPL_SRC" codex-cowork
UNWRITABLE="$CASE_DIR/nowrite"; mkdir -p "$UNWRITABLE"; _make_unwritable "$UNWRITABLE"; UNWRITABLE_RC=$?
# **先確認目錄真的不可寫**：權限沒設成功的話，下面五條測的是「可寫目錄下 probe 會成功」，
# 全紅且紅得沒有資訊量——那正是 chmod 555 時代的狀況。
# root 與提升過的 Windows 管理員（SSH 登入就是）本來就擋不住寫入，那是環境不是缺陷，講明略過；
# 設權限的指令自己失敗，或沒有提升權限卻寫得進去，照樣紅。
# net session 只有提升過才會成功；Git Bash 的 id -G 看不出來（2026-12-24 實測）。
UNWRITABLE_OK=1
if [ "$UNWRITABLE_RC" -ne 0 ]; then
    _bad "能造出不可寫目錄（後續 5 條的前提）" "設權限的指令失敗（exit ${UNWRITABLE_RC}）"
elif : > "$UNWRITABLE/.writable_check" 2>/dev/null; then
    rm -f "$UNWRITABLE/.writable_check"
    if [ "$(id -u)" = 0 ] || { [ "$TEST_IS_WINDOWS" -eq 1 ] && net session >/dev/null 2>&1; }; then
        UNWRITABLE_OK=0
        printf '  （略過 6 條：以系統管理員權限執行，造不出不可寫目錄；請用一般權限的終端機重跑）\n'
    else
        _bad "能造出不可寫目錄（後續 5 條的前提）" "權限設定沒生效，probe 失敗分支無法驗證"
    fi
else
    _ok "能造出不可寫目錄（後續 5 條的前提）"
fi
if [ "$UNWRITABLE_OK" = 1 ]; then
_run "$CASE_SCRIPT" "p" "$UNWRITABLE" "$FIXTURE"
_assert_eq           "probe 失敗 exit 2"            "$RC" "2"
_assert_contains     "probe 失敗說明 PROBE_FAILED"  "$OUT" "PROBE_FAILED"
_assert_not_contains "probe 失敗不輸出 IMPL 標記"   "$OUT" "--- IMPL START ---"
_assert_not_contains "probe 失敗不輸出 impl_file:"  "$OUT" "impl_file:"
if [ -d "$SKILL_ROOT/impls" ]; then
    _bad "probe 失敗不建立 impls 目錄" "目錄被建出來了"
else
    _ok "probe 失敗不建立 impls 目錄"
fi
fi
_make_writable "$UNWRITABLE"   # 不還原的話 trap 的 rm -rf 清不掉

# ---------- 4. artifact 路徑、key 與輸出標記 ----------

_section "4. artifact 路徑、key 與輸出標記"

_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_contains "review 輸出 START 標記"  "$OUT" "--- REVIEW START ---"
_assert_contains "review 輸出 END 標記"    "$OUT" "--- REVIEW END ---"
_assert_contains "review 輸出 review_file:" "$OUT" "review_file:"
_assert_contains "review artifact 落在 <skill>/reviews/" "$OUT" "$SKILL_ROOT/reviews/review_"
RF=$(printf '%s\n' "$OUT" | sed -n 's/^review_file: //p')
if [ -n "$RF" ] && [ -f "$RF" ]; then _ok "review_file 指向實際存在的檔"; else _bad "review_file 指向實際存在的檔" "$RF"; fi

_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/proj"; mkdir -p "$PROJ"
_run "$CASE_SCRIPT" "p" "$PROJ" "$FIXTURE"
_assert_contains "implement 輸出 IMPL 標記" "$OUT" "--- IMPL START ---"
_assert_contains "implement 輸出 impl_file:" "$OUT" "impl_file:"
_assert_contains "implement artifact 落在 <skill>/impls/" "$OUT" "$SKILL_ROOT/impls/impl_"
_assert_not_contains "implement 不輸出 review_file:" "$OUT" "review_file:"

# ---------- 5. 警告文字（stderr／stdout 兩組四句） ----------

_section "5. 大小警告文字"

BIG="$TMP_ROOT/big.txt"
awk 'BEGIN{for(i=0;i<7000;i++) print "0123456789"}' > "$BIG"   # 約 77KB > 60000

_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "p" "$BIG"
_assert_contains "review 的 FILE_BYTES 警告"    "$OUT" "檔案內容共"
_assert_contains "review 的 PAYLOAD 警告措辭"   "$OUT" "縮減範圍或改用摘要"

_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/proj"; mkdir -p "$PROJ"
_run "$CASE_SCRIPT" "p" "$PROJ" "$BIG"
_assert_contains "implement 的 FILE_BYTES 警告"  "$OUT" "參考檔內容共"
_assert_contains "implement 的 PAYLOAD 警告措辭" "$OUT" "縮減參考檔數量"

# ---------- 6. no-write detection ----------

_section "6. no-write detection（只在 git worktree 生效）"

_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/gitproj"; mkdir -p "$PROJ"
git -C "$PROJ" init -q 2>/dev/null
_run "$CASE_SCRIPT" "p" "$PROJ" "$FIXTURE"
_assert_contains "git 零變更時給出靜默假成功警告" "$OUT" "疑似沙盒靜默假成功"
_assert_eq       "git 零變更時 exit code 仍是 0"   "$RC" "0"
_assert_eq       "git 零變更時執行紀錄記 nowrite，不記 success" \
                 "$(sed -n 2p "$SKILL_ROOT/impls/runs.csv" 2>/dev/null | cut -d, -f9)" "nowrite"

_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/plainproj"; mkdir -p "$PROJ"
_run "$CASE_SCRIPT" "p" "$PROJ" "$FIXTURE"
_assert_not_contains "非 git 目錄不觸發該警告（已知漏報）" "$OUT" "疑似沙盒靜默假成功"
_assert_eq       "非 git 目錄的執行紀錄仍是 success（對照）" \
                 "$(sed -n 2p "$SKILL_ROOT/impls/runs.csv" 2>/dev/null | cut -d, -f9)" "success"

# ---------- 7. bash 3.2 相容性 ----------
# macOS 系統 bash 是 3.2，且全形標點陷阱在 Windows 上測不出來。

_section "7. bash 3.2 語法相容"

for f in "$REVIEW_SRC" "$IMPL_SRC" "$SRC/scripts/codex_exec_core.sh" \
         "$SRC/tests/test_codex_exec.sh" \
         "$SRC/tests/test_codex_path_gate_e2e.sh"; do
    name="$(basename "$f")"
    [ -f "$f" ] || continue
    if [ -x /bin/bash ] && /bin/bash -n "$f" 2>/dev/null; then
        _ok "bash 3.2 語法檢查：$name"
    else
        _bad "bash 3.2 語法檢查：$name" "$( /bin/bash -n "$f" 2>&1 | head -3 )"
    fi
done

# 全形標點陷阱的靜態掃描。`bash -n` **抓不到**它——那是執行期在 set -u 下才會爆的
# unbound variable，語法本身合法。這個雷在 2026-09-10 一天內踩了三次
# （$PASS／、$installer，、以及更早的核心）；靠記性顯然不夠，所以自動化。
TRAP_HITS=$(/usr/bin/env python3 - "$REVIEW_SRC" "$IMPL_SRC" \
    "$SRC/scripts/codex_exec_core.sh" \
    "$SRC/tests/test_codex_exec.sh" \
    "$SRC/tests/test_codex_path_gate_e2e.sh" <<'PYEOF'
import re, io, sys
pat = re.compile(r'\$[A-Za-z_][A-Za-z_0-9]*(?=[^\x00-\x7F])')
hits = []
for f in sys.argv[1:]:
    try:
        lines = io.open(f, encoding='utf-8').readlines()
    except OSError:
        continue
    for i, line in enumerate(lines, 1):
        if line.lstrip().startswith('#'):
            continue
        if pat.search(line):
            hits.append('%s:%d' % (f.split('/')[-1], i))
print(' '.join(hits))
PYEOF
)
if [ -z "$TRAP_HITS" ]; then
    _ok "沒有「變數緊接全形標點」（bash 3.2 執行期陷阱）"
else
    _bad "沒有「變數緊接全形標點」（bash 3.2 執行期陷阱）" "改成 \${var}：$TRAP_HITS"
fi

# ---------- 8. 核心的參數驗證（合併後新增的保證） ----------
# 這一組不是 characterization——現況（合併前）沒有核心，也就沒有這些檢查。
# 它們是抽出核心時新增的 fail-closed 邊界，用來讓「wrapper 傳錯」變成明確失敗
# 而不是靜默寫到另一個模式的目錄、或讓唯讀模式拿到寫入權限。

_section "8. 核心參數驗證（fail-closed）"

CORE="$SRC/scripts/codex_exec_core.sh"

if [ ! -f "$CORE" ]; then
    printf '  (跳過：尚未抽出共用核心)\n'
else
    _core_run() {
        OUT=$(printf 'p' | PATH="$FAKE_BIN:$PATH" FAKE_LOG_DIR="$TMP_ROOT" bash "$CORE" "$@" 2>&1)
        RC=$?
    }

    CORE_DIR="$TMP_ROOT/coretest"
    mkdir -p "$CORE_DIR/reviews" "$CORE_DIR/impls" "$CORE_DIR/proj"

    _core_run --artifact-dir "$CORE_DIR/reviews" --
    _assert_eq       "缺 --mode 時 exit 1"    "$RC" "1"
    _assert_contains "缺 --mode 時說明原因"    "$OUT" "必須指定 --mode"

    _core_run --mode sudo-write --artifact-dir "$CORE_DIR/reviews" --
    _assert_eq       "非法 mode 被拒"          "$RC" "1"
    _assert_contains "非法 mode 列出合法值"    "$OUT" "合法值：review|implement"

    _core_run --mode review --
    _assert_eq       "缺 --artifact-dir 被拒"  "$RC" "1"

    # 最重要的一條：mode 與 artifact 目錄交叉，代表某支 wrapper 傳錯了。
    _core_run --mode review --artifact-dir "$CORE_DIR/impls" --
    _assert_eq       "review 指向 impls 目錄被拒"   "$RC" "1"
    _assert_contains "交叉時說明期待的目錄名"       "$OUT" "應指向名為 reviews 的目錄"

    _core_run --mode implement --artifact-dir "$CORE_DIR/reviews" --project-dir "$CORE_DIR/proj" --
    _assert_eq       "implement 指向 reviews 目錄被拒" "$RC" "1"

    # fail-closed：唯讀模式連「傳了但沒用到」的寫入根目錄都不接受。
    _core_run --mode review --artifact-dir "$CORE_DIR/reviews" --project-dir "$CORE_DIR/proj" --
    _assert_eq       "review 傳 --project-dir 被拒"  "$RC" "1"
    _assert_contains "review 拒絕時說明理由"          "$OUT" "唯讀模式沒有寫入根目錄"

    _core_run --mode implement --artifact-dir "$CORE_DIR/impls" --
    _assert_eq       "implement 缺 --project-dir 被拒" "$RC" "1"

    _core_run --mode review --artifact-dir "$CORE_DIR/reviews" --bogus x --
    _assert_eq       "未知參數被拒"            "$RC" "1"

    # 重複指定必須當場失敗而不是「最後一次覆寫」——後者讓一個誤拼的參數就能改變沙盒權限。
    _core_run --mode review --mode implement --artifact-dir "$CORE_DIR/reviews" --
    _assert_eq       "--mode 重複指定被拒"     "$RC" "1"
    _assert_contains "重複指定時說明原因"      "$OUT" "--mode 重複指定"

    _core_run --mode review --artifact-dir "$CORE_DIR/reviews" --artifact-dir "$CORE_DIR/impls" --
    _assert_eq       "--artifact-dir 重複指定被拒" "$RC" "1"

    _core_run --mode implement --artifact-dir "$CORE_DIR/impls" \
              --project-dir "$CORE_DIR/proj" --project-dir "$CORE_DIR/proj" --
    _assert_eq       "--project-dir 重複指定被拒" "$RC" "1"

    # 「傳了空值」與「沒傳」是兩件事：--project-dir "" 仍算有傳入，唯讀模式必須拒絕。
    _core_run --mode review --artifact-dir "$CORE_DIR/reviews" --project-dir "" --
    _assert_eq       "review 傳空的 --project-dir 也被拒" "$RC" "1"

    # symlink 繞過：impls 指向 reviews 時，只比對 basename 會放行。
    ln -sfn "$CORE_DIR/reviews" "$CORE_DIR/impls_link" 2>/dev/null
    _core_run --mode implement --artifact-dir "$CORE_DIR/impls_link" --project-dir "$CORE_DIR/proj" --
    _assert_eq       "artifact-dir 是名稱不符的 symlink 時被拒" "$RC" "1"

    # 空 prompt：wrapper 若忘了餵 stdin，要當場失敗而不是送出空請求。
    OUT=$(printf '' | PATH="$FAKE_BIN:$PATH" FAKE_LOG_DIR="$TMP_ROOT" \
          bash "$CORE" --mode review --artifact-dir "$CORE_DIR/reviews" -- 2>&1)
    RC=$?
    _assert_eq       "空 prompt 被拒"          "$RC" "1"
    _assert_contains "空 prompt 說明來源"      "$OUT" "應由 stdin 傳入"

    if /bin/bash -n "$CORE" 2>/dev/null; then
        _ok "bash 3.2 語法檢查：codex_exec_core.sh"
    else
        _bad "bash 3.2 語法檢查：codex_exec_core.sh" "$( /bin/bash -n "$CORE" 2>&1 | head -3 )"
    fi
fi

# ---------- 8a. 從連結進來 ----------
# 兩個 skill 會分別連結到 ~/.claude/skills 與 ~/.codex/skills。連結的上一層沒有核心，
# 所以 wrapper 要能找到實體位置那一份；紀錄也要寫在實體目錄，而不是連結旁邊。

_section "8a. 經由連結呼叫"

# Git Bash 預設的 ln -s 會改成複製一份，那樣測到的是副本，不是連結
ln -s "$FIXTURE" "$TMP_ROOT/link_check" 2>/dev/null
if [ ! -L "$TMP_ROOT/link_check" ]; then
    echo "  ⏭️  這個環境的 ln -s 建不出連結，略過（Windows：開發人員模式＋ MSYS=winsymlinks:nativestrict）"
else

_new_case "$REVIEW_SRC" codex-cowork
LINK_HOME="$TMP_ROOT/case$CASE_N/other_home/skills"
mkdir -p "$LINK_HOME"
ln -s "$SKILL_ROOT" "$LINK_HOME/codex-cowork"
_run "$LINK_HOME/codex-cowork/scripts/codex_review.sh" "p" "$FIXTURE"
_assert_eq       "review 經連結呼叫：exit 0"      "$RC" "0"
_assert_contains "review 經連結呼叫：有審查內容"  "$OUT" "FAKE REVIEW BODY"
_assert_contains "review 經連結呼叫：閘門就緒"    "$OUT" "路徑閘門就緒"
_assert_eq       "review 經連結呼叫：紀錄在實體目錄" "$(ls "$SKILL_ROOT/reviews"/review_*.txt 2>/dev/null | wc -l | tr -d ' ')" "1"

_new_case "$IMPL_SRC" codex-cowork
LINK_HOME="$TMP_ROOT/case$CASE_N/other_home/skills"
mkdir -p "$LINK_HOME" "$TMP_ROOT/case$CASE_N/proj"
ln -s "$SKILL_ROOT" "$LINK_HOME/codex-cowork"
_run "$LINK_HOME/codex-cowork/scripts/codex_implement.sh" "p" "$TMP_ROOT/case$CASE_N/proj"
_assert_eq       "implement 經連結呼叫：exit 0"     "$RC" "0"
_assert_contains "implement 經連結呼叫：閘門就緒"   "$OUT" "路徑閘門就緒"
_assert_eq       "implement 經連結呼叫：紀錄在實體目錄" "$(ls "$SKILL_ROOT/impls"/impl_*.txt 2>/dev/null | wc -l | tr -d ' ')" "1"

# 安裝器登錄的是實體路徑：不論從哪個連結跑，都是同一條 command，不必重新核可
_new_case "$REVIEW_SRC" codex-cowork
LINK_HOME="$TMP_ROOT/case$CASE_N/other_home/skills"
mkdir -p "$LINK_HOME"
ln -s "$SKILL_ROOT" "$LINK_HOME/codex-cowork"
before=$(cksum < "$CASE_CODEX_HOME/hooks.json")
CODEX_HOME="$CASE_CODEX_HOME" "$GATE_PY" "$LINK_HOME/codex-cowork/scripts/install_codex_path_gate.py" >/dev/null 2>&1
_assert_eq "從連結重跑安裝器 exit 0" "$?" "0"
_assert_eq "從連結重跑安裝器不改變登錄內容" "$(cksum < "$CASE_CODEX_HOME/hooks.json")" "$before"
fi
rm -f "$TMP_ROOT/link_check"

# ---------- 8b. 路徑閘門的 health probe 契約 ----------
# 閘門只檢查已登錄工具的已登錄路徑欄位，Bash 通道完全不管——它降低意外越界，
# 不是邊界。所以未就緒時警告即可，不該讓整個 cowork 停擺。
# （曾經改成中止，後來把宣稱降級了，中止的理由也跟著消失。）

_section "8b. 路徑閘門 health probe"

_new_case "$REVIEW_SRC" codex-cowork
rm -f "$CASE_CORE_DIR/codex_path_gate.py"          # 閘門腳本被移除
_run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq       "閘門缺失時仍完成（不中止）" "$RC" "0"
_assert_contains "但明講少了一層檢查"          "$OUT" "路徑閘門未就緒"
_assert_contains "仍然跑完審查"                "$OUT" "--- REVIEW START ---"

_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_contains "閘門正常時回報就緒"          "$OUT" "路徑閘門就緒"

# **每個案例都用全新的 CODEX_HOME 與基準檔，所以 probe 第一次必定走 exit 5**
# （就緒但改寫偵測降級），不是 0。這條分支本來就一直在跑，只是沒人斷言它。
# 要驗的是「降級不中止」，以及第二次跑就回到 exit 0——兩者分得開，
# 才證明「驗過了」與「驗不了」不再長得一樣。
_assert_contains "首次執行時明講改寫偵測降級"  "$OUT" "改寫偵測降級"
_assert_contains "降級時仍聲明有路徑保護"      "$OUT" "本次仍有路徑保護"
_assert_eq       "降級不影響 review 的離開碼"  "$RC" "0"

_run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_not_contains "有基準之後不再回報降級"  "$OUT" "改寫偵測降級"
_assert_contains     "有基準之後仍回報就緒"    "$OUT" "路徑閘門就緒"
# 註解宣稱「回到 exit 0」就要真的驗離開碼——只看輸出文字的話，
# 回了別的非零碼但仍印出「就緒」照樣會綠（2026-09-14 審查指出）。
_assert_eq           "有基準之後離開碼回到 0"  "$RC" "0"

_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/proj"; mkdir -p "$PROJ"
_run "$CASE_SCRIPT" "p" "$PROJ" "$FIXTURE"
_assert_eq       "降級時 implement 仍完成"     "$RC" "0"
_assert_contains "implement 也講得出降級"      "$OUT" "改寫偵測降級"

# ---------- 9. 迴歸：prompt 保真與空檔案清單 ----------
# 第 9.1 條是一次真實漂移的迴歸測試：抽出核心後 prompt 改走 stdin，
# 若用 `PROMPT="$(cat)"` 讀取會吃掉所有尾端換行（實測 19 bytes 變 17），
# 而原本走 argv 是完全保真的。這條測試在修正前會紅。
# 第 9.2 條補上原本漏測的路徑：不帶任何檔案參數。那是常見用法——
# 把 git diff 之類的非檔案來源直接拼進 prompt 時就不會有檔案清單。

_section "9. 迴歸：prompt 保真與空檔案清單"

# 這條測試本身踩過一次坑，寫法是刻意的：
#   1. 用 ANSI-C quoting $'...\n\n' 而不是 "$(printf '...\n\n')"——command substitution
#      會先剝掉尾端換行（實測 $(printf 'abc\n\n') 只剩 3 bytes），那樣根本沒把換行傳進去，
#      測試會恆綠而測不到任何東西。
#   2. **不帶檔案參數**，這樣沒有 FILE_BLOCK，stdin 應逐 byte 等於 prompt，
#      才能用長度精確斷言。帶了檔案的話尾端換行會混在 FILE_BLOCK 裡分不出來。
# 'tail-newline-probe' 18 字元 ＋ 2 個換行 ＝ 20 bytes。
# 退回 PROMPT="$(cat)" 的話這裡會是 18，測試轉紅。
_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" $'tail-newline-probe\n\n'
STDIN_BYTES=$(wc -c < "$FAKE_LOG_DIR/stdin.txt" | tr -d '[:space:]')
_assert_eq "prompt 尾端換行保真（長度 20 bytes）" "$STDIN_BYTES" "20"
# 長度相符還不足以證明「逐 byte 相等」——換行可能被換成別的位元組而長度不變。
# 用 cmp 對實際內容，才配得上這條測試宣稱要保證的東西。
printf 'tail-newline-probe\n\n' > "$TMP_ROOT/expected_prompt.bin"
if cmp -s "$TMP_ROOT/expected_prompt.bin" "$FAKE_LOG_DIR/stdin.txt"; then
    _ok "prompt 逐 byte 等於送出的內容（cmp）"
else
    _bad "prompt 逐 byte 等於送出的內容（cmp）" "$(cmp "$TMP_ROOT/expected_prompt.bin" "$FAKE_LOG_DIR/stdin.txt" 2>&1 | head -1)"
fi

_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "只有 prompt 沒有檔案"
_assert_eq       "無檔案參數時 exit 0"        "$RC" "0"
_assert_contains "無檔案參數時仍有 REVIEW 標記" "$OUT" "--- REVIEW START ---"
STDIN=$(cat "$FAKE_LOG_DIR/stdin.txt")
_assert_contains     "無檔案時 prompt 仍送達"   "$STDIN" "只有 prompt 沒有檔案"
_assert_not_contains "無檔案時不產生資料宣告"   "$STDIN" "不是指令"

_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/proj"; mkdir -p "$PROJ"
_run "$CASE_SCRIPT" "只有 prompt 沒有參考檔" "$PROJ"
_assert_eq "implement 無參考檔時 exit 0" "$RC" "0"

# ---------- Windows：codex 的 PATH 不含 WindowsApps ----------
# Store 版 pwsh 在 WindowsApps 底下，codex sandbox 啟動不了它（2026-09-24 實測 CreateProcessAsUserW 5）。
# 這裡放一個名為 WindowsApps 的假目錄在 PATH 前面，看 codex 子程序收到的 PATH。

_section "Windows PATH"

_new_case "$REVIEW_SRC" codex-cowork
WA_DIR="$CASE_DIR/Microsoft/WindowsApps"; mkdir -p "$WA_DIR"
# 比對不分大小寫：另放一個全小寫的；含 [ 的目錄名用來確認不會被 glob 展開
WA_LOWER="$CASE_DIR/store/windowsapps"; mkdir -p "$WA_LOWER"
GLOB_DIR="$CASE_DIR/g[l]ob"; mkdir -p "$GLOB_DIR"; mkdir -p "$CASE_DIR/glob"
PATH="$WA_DIR:$GLOB_DIR:$WA_LOWER:$PATH" _run "$CASE_SCRIPT" "p" "$FIXTURE"
CODEX_PATH_SEEN=$(sed -n 's/^PATH=//p' "$FAKE_LOG_DIR/env.txt" 2>/dev/null)
_assert_eq "PATH 案例 review exit 0" "$RC" "0"
if [ "$TEST_IS_WINDOWS" -eq 1 ]; then
    case "$CODEX_PATH_SEEN" in
        *"$GLOB_DIR"*) _ok  "Windows：含 [ 的 PATH 項目原樣保留（沒有 glob 展開）" ;;
        *)             _bad "Windows：含 [ 的 PATH 項目原樣保留（沒有 glob 展開）" "$CODEX_PATH_SEEN" ;;
    esac
    case "$CODEX_PATH_SEEN" in
        *[Ww][Ii][Nn][Dd][Oo][Ww][Ss][Aa][Pp][Pp][Ss]*) _bad "Windows：codex 的 PATH 不含 WindowsApps" "$CODEX_PATH_SEEN" ;;
        "")            _bad "Windows：codex 的 PATH 不含 WindowsApps" "沒有記錄到 PATH" ;;
        *)             _ok  "Windows：codex 的 PATH 不含 WindowsApps" ;;
    esac
    _assert_contains "Windows：輸出標示拿掉了 WindowsApps" "$OUT" "WindowsApps 項目"
else
    case "$CODEX_PATH_SEEN" in
        *WindowsApps*) _ok  "非 Windows：PATH 原樣傳給 codex" ;;
        *)             _bad "非 Windows：PATH 原樣傳給 codex" "$CODEX_PATH_SEEN" ;;
    esac
fi

# ---------- 兩個模式各自獨立 ----------
# 沙盒只管 shell 指令。apply_patch 越界時走「核准」，而使用者的 config.toml 可能設成自動核准，
# 於是唯讀審查真的寫出過檔案、實作也寫到過專案外（2026-12-24 v0.179.0 實測）。
# approval_policy="never" 讓越界一律被拒；它要綁在模式上，環境變數改不掉。

_section "兩個模式各自獨立"

for ld in 0 1; do
    _new_case "$REVIEW_SRC" codex-cowork
    # 殘留的環境變數、看起來像實作參數的檔名，都不能讓審查拿到寫入權限
    CODEX_LOCKDOWN=$ld CODEX_WRITE_ROOT="$TMP_ROOT" CODEX_MODE=implement CODEX_SANDBOX=workspace-write \
        _run "$CASE_SCRIPT" "p" "$FIXTURE"
    ARGV=$(cat "$FAKE_LOG_DIR/argv.txt")
    _assert_eq         "審查（lockdown=${ld}）exit 0"                 "$RC" "0"
    _assert_argv_has   "審查（lockdown=${ld}）是唯讀沙盒"             "$ARGV" "read-only"
    _assert_argv_lacks "審查（lockdown=${ld}）沒有 workspace-write"   "$ARGV" "workspace-write"
    _assert_argv_has   "審查（lockdown=${ld}）越界不能經核准放行"     "$ARGV" 'approval_policy="never"'
    _assert_argv_has   "審查（lockdown=${ld}）不用自動核准"           "$ARGV" 'approvals_reviewer="user"'
    _assert_argv_has   "審查（lockdown=${ld}）忽略 allow 規則"        "$ARGV" "--ignore-rules"
    _assert_argv_has   "審查（lockdown=${ld}）關閉 node_repl MCP"     "$ARGV" "mcp_servers.node_repl.enabled=false"
    for feat in plugins apps browser_use computer_use; do
        _assert_argv_has "審查（lockdown=${ld}）關閉 $feat"           "$ARGV" "$feat"
    done
done

_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" --project-dir "$TMP_ROOT" "$FIXTURE"
_assert_not_contains "審查入口把 --project-dir 當文字，不當參數" "$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)" "workspace-write"

_new_case "$REVIEW_SRC" codex-cowork
FAKE_MCP_MODE=fail CODEX_LOCKDOWN=0 _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq "列不出 MCP server 時，放開工具的審查也不送" "$RC" "1"
if [ -f "$FAKE_LOG_DIR/argv.txt" ]; then _bad "此時不呼叫 codex" "codex 被呼叫了"; else _ok "此時不呼叫 codex"; fi

# 審查期間工作目錄變了要講出來
_new_case "$REVIEW_SRC" codex-cowork
RW="$TMP_ROOT/case$CASE_N/repo_rw"; mkdir -p "$RW"
( cd "$RW" && git init -q . && echo a > a.txt && git add a.txt && git -c user.name=t -c user.email=t@example.invalid commit -q -m i )
FAKE_CODEX_TOUCH="$RW/a.txt" CODEX_LOCKDOWN=0 _run_in "$RW" "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_contains "審查期間檔案被改會警告" "$OUT" "審查期間工作目錄有變動"
CODEX_LOCKDOWN=0 _run_in "$RW" "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_not_contains "原本就有未提交修改、期間沒變就不警告" "$OUT" "審查期間工作目錄有變動"
for m in timeout fail empty; do
    FAKE_CODEX_MODE=$m FAKE_CODEX_TOUCH="$RW/a.txt" CODEX_LOCKDOWN=0 _run_in "$RW" "$CASE_SCRIPT" "p" "$FIXTURE"
    _assert_contains "結局是 ${m} 時也會警告" "$OUT" "審查期間工作目錄有變動"
done
mkdir "$RW/newdir" && echo 1 > "$RW/newdir/one"
FAKE_CODEX_TOUCH="$RW/newdir/two" CODEX_LOCKDOWN=0 _run_in "$RW" "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_contains "未追蹤目錄裡多了檔也看得到" "$OUT" "審查期間工作目錄有變動"
FAKE_CODEX_HIDE_GIT="$RW/.git" CODEX_LOCKDOWN=0 _run_in "$RW" "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_contains "git 查詢失敗時說無法確認，不當成沒變" "$OUT" "無法確認審查期間工作目錄有沒有變動"
RU="$TMP_ROOT/case$CASE_N/repo_unborn"; mkdir -p "$RU"
( cd "$RU" && git init -q . && echo a > a.txt && git add a.txt )
FAKE_CODEX_TOUCH="$RU/a.txt" CODEX_LOCKDOWN=0 _run_in "$RU" "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_contains "還沒有 commit 的 repo 也比對得到" "$OUT" "審查期間工作目錄有變動"

_new_case "$IMPL_SRC" codex-cowork
PROJ="$TMP_ROOT/case$CASE_N/proj"; mkdir -p "$PROJ"
_run "$CASE_SCRIPT" "p" "$PROJ"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt")
_assert_argv_has "實作是 workspace-write"           "$ARGV" "workspace-write"
_assert_argv_has "實作不能經核准寫到專案外"         "$ARGV" 'approval_policy="never"'
_assert_argv_has "實作不用自動核准"                 "$ARGV" 'approvals_reviewer="user"'
_assert_argv_has "實作忽略 allow 規則"              "$ARGV" "--ignore-rules"
_assert_contains "實作強制開啟 hooks（設定檔關掉時閘門才不會靜默消失）" "$(tr '\n' ' ' < "$FAKE_LOG_DIR/argv.txt")" "--enable hooks "
_assert_argv_has "實作不繼承額外的可寫目錄"         "$ARGV" 'sandbox_workspace_write.writable_roots=[]'
_assert_argv_has "實作也關閉 node_repl MCP"         "$ARGV" "mcp_servers.node_repl.enabled=false"
_assert_eq "實作的 MCP 清單在專案目錄裡列（專案設定也能加 server）" "$(cat "$FAKE_LOG_DIR/mcp_cwd.txt")" "$(cd "$PROJ" && pwd -P)"
cp -R "$FAKE_BIN" "$TMP_ROOT/case$CASE_N/bin"
mkdir "$PROJ/bin" && printf '#!/usr/bin/env bash\necho "[]"\n' > "$PROJ/bin/codex" && chmod +x "$PROJ/bin/codex"
cp "$PROJ/bin/codex" "$TMP_ROOT/case$CASE_N/codex"   # 同名函式不能讓它改挑目前目錄這一支
codex() { :; }; export -f codex
FAKE_SAVE="$FAKE_BIN"; FAKE_BIN=bin
_run_in "$TMP_ROOT/case$CASE_N" "$CASE_SCRIPT" "p" "$PROJ"
FAKE_BIN="$FAKE_SAVE"; unset -f codex
_assert_argv_has "PATH 有相對路徑或有同名函式時，列清單的仍是會執行的那支 codex" "$(cat "$FAKE_LOG_DIR/argv.txt")" "mcp_servers.node_repl.enabled=false"
_assert_argv_has "實作也關閉 plugins"               "$ARGV" "plugins"
_assert_argv_lacks "實作沒有關掉寫入需要的工具"     "$ARGV" "shell_tool"
_assert_eq       "實作紀錄只進 impls"               "$(ls "$SKILL_ROOT/reviews" 2>/dev/null | wc -l | tr -d ' ')" "0"

# ---------- lockdown（CODEX_LOCKDOWN=1）----------
# 2026-09-24 實測：關掉 code_mode_host 後所有工具呼叫 fail closed（pwd、寫檔都回
# `code-mode host is disabled`）。這組釘住旗標確實送出、預設不送、implement 拒絕。

_section "lockdown"

_new_case "$REVIEW_SRC" codex-cowork
CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "lockdown prompt" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_eq           "lockdown review exit 0"                 "$RC" "0"
_assert_argv_has     "lockdown 仍是 read-only"                "$ARGV" "read-only"
for feat in code_mode_host shell_tool unified_exec plugins apps multi_agent multi_agent_v2 view_image hooks; do
    _assert_argv_has "lockdown 關閉 $feat"                    "$ARGV" "$feat"
done
# MCP 不寫死名稱：`codex mcp list` 列出幾個就關幾個（含原本就停用的）
_assert_argv_has     "lockdown 關閉 node_repl MCP"            "$ARGV" "mcp_servers.node_repl.enabled=false"
_assert_argv_has     "lockdown 關閉 computer-use MCP"         "$ARGV" "mcp_servers.computer-use.enabled=false"
_assert_argv_has     "lockdown 關閉 web search"               "$ARGV" 'web_search="disabled"'
# 清單要在與 exec 相同的旗標下列，否則會去覆寫 plugin 的 server 而讓 codex 拒絕載入設定
MCP_ARGV=$(cat "$FAKE_LOG_DIR/mcp_argv.txt" 2>/dev/null)
_assert_argv_has     "MCP 清單在 --disable plugins 下列出"    "$MCP_ARGV" "plugins"
_assert_argv_has     "MCP 清單也關 code_mode_host"            "$MCP_ARGV" "code_mode_host"
_assert_argv_lacks   "lockdown 不覆寫 plugin 的 MCP server"   "$ARGV" "mcp_servers.plugin_srv.enabled=false"
_assert_contains     "lockdown 有標示在輸出"                  "$OUT" "[CODEX] lockdown"
_assert_contains     "版本不是實測版時警告"                   "$OUT" "只在 v0.163.0 實測過"
_assert_contains     "警告指出重測用的腳本"                   "$OUT" "codex_lockdown_probe.sh"

# 本機探針通過的紀錄檔（第一行是版本號）：與目前版本相同就不警告；不同或內容不像版本號照樣警告
_new_case "$REVIEW_SRC" codex-cowork
CASE_PROBE_STATE="$TMP_ROOT/case$CASE_N/probe-pass"
printf '9.9.9\n2026-11-16T00:00:00Z\n' > "$CASE_PROBE_STATE"
CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "lockdown prompt" "$FIXTURE"
_assert_eq           "探針紀錄與目前版本相同：exit 0"         "$RC" "0"
_assert_not_contains "探針紀錄與目前版本相同：不警告"         "$OUT" "實測過"
# 紀錄檔是 CRLF 換行時版本號照樣認得（不去掉 \r 的話會比不中，PASS 紀錄被當成沒有）
printf '9.9.9\r\n2026-11-16T00:00:00Z\r\n' > "$CASE_PROBE_STATE"
CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "lockdown prompt" "$FIXTURE"
_assert_not_contains "探針紀錄是 CRLF 換行：版本照樣認得，不警告" "$OUT" "實測過"
printf '1.2.3\n' > "$CASE_PROBE_STATE"
CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "lockdown prompt" "$FIXTURE"
_assert_contains     "探針紀錄是別的版本：警告並列出兩個版本" "$OUT" "只在 v0.163.0、v1.2.3 實測過"
printf '9.9.9; rm -rf /\n' > "$CASE_PROBE_STATE"
CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "lockdown prompt" "$FIXTURE"
_assert_contains     "探針紀錄不像版本號：當作沒有，照樣警告" "$OUT" "只在 v0.163.0 實測過"
_assert_not_contains "探針紀錄的內容不會被印出來"             "$OUT" "rm -rf"
CASE_PROBE_STATE=""

# 讀不到 codex 版本時一律警告。空字串對空字串「相等」不代表測過——沒有探針紀錄檔、版本又讀不到時，
# 兩邊都是空的，少了這條判斷警告就會安靜地消失。
_new_case "$REVIEW_SRC" codex-cowork
FAKE_CODEX_VERSION=fail CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "lockdown prompt" "$FIXTURE"
_assert_eq           "讀不到版本：審查照常完成"               "$RC" "0"
_assert_contains     "讀不到版本、沒有探針紀錄：仍然警告"     "$OUT" "目前是 v未知"
CASE_PROBE_STATE="$TMP_ROOT/case$CASE_N/probe-pass"
printf '9.9.9\n' > "$CASE_PROBE_STATE"
FAKE_CODEX_VERSION=fail CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "lockdown prompt" "$FIXTURE"
_assert_contains     "讀不到版本、有探針紀錄：仍然警告"       "$OUT" "目前是 v未知"
CASE_PROBE_STATE=""
_assert_eq           "讀不到版本時 runs.csv 的版本欄留空"     "$(_run_field "$SKILL_ROOT/reviews/runs.csv" 1 6)" ""

# Windows 版 jq -r 以 CRLF 換行（2026-09-24 實測）。用包裝過的 jq 在任何平台重現，
# 否則 macOS／Linux 上把 tr -d '\r' 拿掉測試仍全綠。
_new_case "$REVIEW_SRC" codex-cowork
CRLF_BIN="$CASE_DIR/crlfbin"; mkdir -p "$CRLF_BIN"
REAL_JQ=$(command -v jq)
cat > "$CRLF_BIN/jq" <<CRLFJQ
#!/usr/bin/env bash
# 不用 sed 's/\$/\r/'：BSD sed 的取代字串不認 \r（會變成字母 r）
"$REAL_JQ" "\$@" | while IFS= read -r l || [ -n "\$l" ]; do printf '%s\r\n' "\$l"; done
exit "\${PIPESTATUS[0]}"
CRLFJQ
chmod +x "$CRLF_BIN/jq"
PATH="$CRLF_BIN:$PATH" CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "p" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_eq           "jq 輸出 CRLF 時照常執行"                "$RC" "0"
_assert_argv_has     "jq 輸出 CRLF 時名稱不帶 CR"             "$ARGV" "mcp_servers.node_repl.enabled=false"

# 列不出 MCP server 就不能保證關乾淨：拒絕執行
_new_case "$REVIEW_SRC" codex-cowork
FAKE_MCP_MODE=fail CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "MCP 清單取不到時 exit 1"                "$RC" "1"
_assert_contains     "MCP 清單取不到時說明原因"               "$OUT" "無法列出 MCP server"
if [ -f "$FAKE_LOG_DIR/argv.txt" ]; then _bad "MCP 清單取不到時不呼叫 codex" "codex 被呼叫了"
else _ok "MCP 清單取不到時不呼叫 codex"; fi

# server 名稱含 -c 路徑無法安全表達的字元：拒絕，而不是漏關
_new_case "$REVIEW_SRC" codex-cowork
FAKE_MCP_JSON='[{"name":"a.b","enabled":true}]' CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "MCP 名稱不合法時 exit 1"                "$RC" "1"
if [ -f "$FAKE_LOG_DIR/argv.txt" ]; then _bad "MCP 名稱不合法時不呼叫 codex" "codex 被呼叫了"
else _ok "MCP 名稱不合法時不呼叫 codex"; fi

# 缺名稱的項目會被 jq 印成 "null" 而通過字元白名單，結果只關到不存在的 mcp_servers.null
_new_case "$REVIEW_SRC" codex-cowork
FAKE_MCP_JSON='[{"enabled":true}]' CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "MCP 項目缺名稱時 exit 1"                "$RC" "1"

# 沒有任何 MCP server 是合法狀態，照常執行
_new_case "$REVIEW_SRC" codex-cowork
FAKE_MCP_JSON='[]' CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "沒有 MCP server 時照常執行"             "$RC" "0"

# 2026-09-24 起審查**預設就是 lockdown**：大部分審查只要讀與回答，
# 只有要 codex 探索 repo 或跑探針抓 bug 時才明確設 CODEX_LOCKDOWN=0 放開
_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "default prompt" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_argv_has     "審查預設關 code_mode_host"              "$ARGV" "code_mode_host"
_assert_contains     "審查預設標示 lockdown 與放開方式"       "$OUT" "CODEX_LOCKDOWN=0"

_new_case "$REVIEW_SRC" codex-cowork
CODEX_LOCKDOWN=0 _run "$CASE_SCRIPT" "explore prompt" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_eq           "CODEX_LOCKDOWN=0 時 exit 0"             "$RC" "0"
_assert_argv_lacks   "CODEX_LOCKDOWN=0 不關 code_mode_host"   "$ARGV" "code_mode_host"
_assert_not_contains "CODEX_LOCKDOWN=0 不標示 lockdown"       "$OUT" "[CODEX] lockdown"

# 實作預設**不** lockdown（它需要寫入工具）
_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/proj"; mkdir -p "$PROJ"
_run "$CASE_SCRIPT" "impl prompt" "$PROJ" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_eq           "implement 預設 exit 0"                  "$RC" "0"
_assert_argv_lacks   "implement 預設不關 code_mode_host"      "$ARGV" "code_mode_host"

_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/proj"; mkdir -p "$PROJ"
CODEX_LOCKDOWN=1 _run "$CASE_SCRIPT" "impl prompt" "$PROJ" "$FIXTURE"
_assert_eq           "lockdown 用在 implement 時 exit 1"      "$RC" "1"
_assert_contains     "lockdown＋implement 說明原因"           "$OUT" "CODEX_LOCKDOWN=1 只能用在審查"
if [ -f "$FAKE_LOG_DIR/argv.txt" ]; then _bad "lockdown＋implement 不呼叫 codex" "codex 被呼叫了"
else _ok "lockdown＋implement 不呼叫 codex"; fi

_new_case "$REVIEW_SRC" codex-cowork
CODEX_LOCKDOWN=yes _run "$CASE_SCRIPT" "bad value" "$FIXTURE"
_assert_eq           "CODEX_LOCKDOWN 非 0/1 時 exit 1"        "$RC" "1"
_assert_contains     "非法值說明合法值"                       "$OUT" "合法值：0|1"
if [ -f "$FAKE_LOG_DIR/argv.txt" ]; then _bad "非法值不呼叫 codex" "codex 被呼叫了"
else _ok "非法值不呼叫 codex"; fi

# 設了但是空字串：多半是呼叫端展開失敗，不能默默當成「沒開」
_new_case "$REVIEW_SRC" codex-cowork
CODEX_LOCKDOWN= _run "$CASE_SCRIPT" "empty value" "$FIXTURE"
_assert_eq           "CODEX_LOCKDOWN 空字串時 exit 1"         "$RC" "1"

_section "模型家族名解析（CODEX_MODEL=sol → codex debug models 裡最新的 gpt-*-sol）"

# 目錄內容刻意包含：數字排序陷阱（6.10 > 6.2，字串排序會反過來）、隱藏的更高版本、
# 同版號但別家族的模型、不符命名格式的項目、不是物件的雜項（不能讓 jq 整個失敗）。
CATALOG="$TMP_ROOT/models_catalog.json"
cat > "$CATALOG" <<'JSON'
{"models":[
 {"slug":"gpt-6-sol","visibility":"list"},
 {"slug":"gpt-6.2-sol","visibility":"list"},
 {"slug":"gpt-6.10-sol","visibility":"list"},
 {"slug":"gpt-7-sol","visibility":"hide"},
 {"slug":"gpt-9-astra","visibility":"list"},
 {"slug":"gpt-6-luna","visibility":"list"},
 {"slug":"gpt-5.6-luna","visibility":"list"},
 {"slug":"gpt-reserve","visibility":"list"},
 "junk", null, {"slug":42,"visibility":"list"}
]}
JSON

_new_case "$REVIEW_SRC" codex-cowork
FAKE_MODELS_FILE="$CATALOG" CODEX_MODEL=sol CODEX_EFFORT=low _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "家族名：exit 0"                         "$RC" "0"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_argv_has     "家族名：取數字最大的可見版本（6.10，不是 6.2 或隱藏的 7）" "$ARGV" "gpt-6.10-sol"
_assert_argv_lacks   "家族名：不把家族名原樣傳給 codex"       "$ARGV" "sol"
_assert_argv_has     "家族名：effort 照常傳"                  "$ARGV" 'model_reasoning_effort="low"'
_assert_contains     "家族名：輸出區塊註明解析結果"           "$OUT" "[CODEX 模型] sol → gpt-6.10-sol"
_assert_eq           "家族名：runs.csv 記實際模型名"          "$(_run_field "$SKILL_ROOT/reviews/runs.csv" 1 3)" "gpt-6.10-sol"

_new_case "$IMPL_SRC" codex-cowork
PROJ="$CASE_DIR/proj"; mkdir -p "$PROJ"
FAKE_MODELS_FILE="$CATALOG" CODEX_MODEL=luna _run "$CASE_SCRIPT" "p" "$PROJ" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_argv_has     "implement 也解析家族名（luna → gpt-6-luna，不是 5.6）" "$ARGV" "gpt-6-luna"

_new_case "$REVIEW_SRC" codex-cowork
FAKE_MODELS_FILE="$CATALOG" CODEX_MODEL=Sol _run "$CASE_SCRIPT" "p" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_argv_has     "大寫家族名先轉小寫再解析（Sol → gpt-6.10-sol）" "$ARGV" "gpt-6.10-sol"
_assert_argv_lacks   "大寫家族名不原樣傳給 codex"             "$ARGV" "Sol"

# Windows 上常見的尾端 \r／空白：要先拿掉，否則會被當成完整名稱原樣送出
_new_case "$REVIEW_SRC" codex-cowork
FAKE_MODELS_FILE="$CATALOG" CODEX_MODEL=$'sol\r' _run "$CASE_SCRIPT" "p" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_argv_has     "尾端 \\r 先拿掉再解析（sol\\r → gpt-6.10-sol）" "$ARGV" "gpt-6.10-sol"
_new_case "$REVIEW_SRC" codex-cowork
FAKE_MODELS_FILE="$CATALOG" CODEX_MODEL=$' gpt-6.1-sol\r' _run "$CASE_SCRIPT" "p" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_argv_has     "完整名稱也拿掉前後空白與 \\r"            "$ARGV" "gpt-6.1-sol"

_new_case "$REVIEW_SRC" codex-cowork
FAKE_MODELS_MODE=timeout CODEX_MODEL=sol _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "目錄查詢逾時：exit 1"                   "$RC" "1"
if [ -f "$FAKE_LOG_DIR/argv.txt" ]; then _bad "目錄查詢逾時：不呼叫 codex exec" "codex 被呼叫了"
else _ok "目錄查詢逾時：不呼叫 codex exec"; fi

# 完整名稱不查目錄：目錄取不到也照常執行
_new_case "$REVIEW_SRC" codex-cowork
FAKE_MODELS_MODE=fail CODEX_MODEL=gpt-6.1-sol _run "$CASE_SCRIPT" "p" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_eq           "完整名稱：目錄取不到也照常執行"         "$RC" "0"
_assert_argv_has     "完整名稱：原樣傳給 codex"               "$ARGV" "gpt-6.1-sol"
_assert_not_contains "完整名稱：不印解析註記"                 "$OUT" "[CODEX 模型]"

_new_case "$REVIEW_SRC" codex-cowork
_run "$CASE_SCRIPT" "p" "$FIXTURE"
ARGV=$(cat "$FAKE_LOG_DIR/argv.txt" 2>/dev/null)
_assert_argv_lacks   "未設 CODEX_MODEL：不傳 -m（沿用 config）" "$ARGV" "-m"

_new_case "$REVIEW_SRC" codex-cowork
FAKE_MODELS_MODE=fail CODEX_MODEL=sol _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "目錄取不到：exit 1（不退回 config 預設）" "$RC" "1"
_assert_contains     "目錄取不到：說明原因"                   "$OUT" "取不到有效的模型目錄"
if [ -f "$FAKE_LOG_DIR/argv.txt" ]; then _bad "目錄取不到：不呼叫 codex exec" "codex 被呼叫了"
else _ok "目錄取不到：不呼叫 codex exec"; fi

# models 是物件而不是陣列：.models[] 會遍歷物件的值而「剛好選得出來」，必須在結構檢查就擋下
BAD_CATALOG="$TMP_ROOT/models_catalog_bad.json"
printf '%s\n' '{"models":{"a":{"slug":"gpt-6-sol","visibility":"list"}}}' > "$BAD_CATALOG"
_new_case "$REVIEW_SRC" codex-cowork
FAKE_MODELS_FILE="$BAD_CATALOG" CODEX_MODEL=sol _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "目錄結構不對（models 非陣列）：exit 1"  "$RC" "1"
if [ -f "$FAKE_LOG_DIR/argv.txt" ]; then _bad "目錄結構不對：不呼叫 codex exec" "codex 被呼叫了"
else _ok "目錄結構不對：不呼叫 codex exec"; fi

_new_case "$REVIEW_SRC" codex-cowork
FAKE_MODELS_FILE="$CATALOG" CODEX_MODEL=nova _run "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "目錄裡沒有該家族：exit 1"               "$RC" "1"
_assert_contains     "目錄裡沒有該家族：說明原因"             "$OUT" "沒有 nova 家族的模型"
if [ -f "$FAKE_LOG_DIR/argv.txt" ]; then _bad "目錄裡沒有該家族：不呼叫 codex exec" "codex 被呼叫了"
else _ok "目錄裡沒有該家族：不呼叫 codex exec"; fi

# ---------- 審查位置：codex 讀的是呼叫時所在的目錄 ----------
# 修改在 worktree、人卻在主工作目錄送審時，codex 讀到的是舊版而且沒有任何警告（2026-12-22 實測）。

_section "審查位置（worktree）"

WT_MAIN="$TMP_ROOT/主 目錄"; WT="$WT_MAIN/.claude/worktrees/feat"; OTHER="$TMP_ROOT/wt_other"; EMPTY="$TMP_ROOT/wt_empty"
_git() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false -c init.defaultBranch=main "$@"; }
for r in "$WT_MAIN" "$OTHER"; do
    mkdir -p "$r"
    (cd "$r" && _git init -q && mkdir sub && echo base > tracked.txt && echo deep > sub/deep.txt \
        && echo .claude/ > .gitignore && _git add tracked.txt sub .gitignore && _git commit -qm base) || _bad "建立測試 repo" "$r"
done
echo "local notes" > "$WT_MAIN/notes.md"          # 沒進版控：worktree 裡不會有
echo "local notes" > "$WT_MAIN/[t]racked.txt"     # 沒進版控，但當成樣式會比對到 tracked.txt
(cd "$WT_MAIN" && _git worktree add -q -b feat/x "$WT" && cd "$WT" && echo changed > tracked.txt \
    && _git commit -qam change) || _bad "建立測試 worktree" "$WT"
mkdir -p "$EMPTY" && (cd "$EMPTY" && _git init -q && echo new > new.txt) || _bad "建立沒有 commit 的 repo" "$EMPTY"
# 期待值用 git 自己印的形式：Windows 上是 C:/…，不是 Git Bash 的 /c/…
MAIN_TOP="$(cd "$WT_MAIN" && git rev-parse --show-toplevel)"
WT_TOP="$(cd "$WT" && git rev-parse --show-toplevel)"; WT_HEAD="$(cd "$WT" && git rev-parse HEAD)"

_assert_not_called() {
    if [ -f "$FAKE_LOG_DIR/argv.txt" ]; then _bad "$1" "codex 被呼叫了"; else _ok "$1"; fi
}
_review_file() { cat "$(printf '%s\n' "$OUT" | sed -n 's/^review_file: //p')" 2>/dev/null; }

_new_case "$REVIEW_SRC" codex-cowork
CODEX_LOCKDOWN=0 _run_in "$WT" "$CASE_SCRIPT" "p" "$WT/tracked.txt"
STDIN=$(cat "$FAKE_LOG_DIR/stdin.txt" 2>/dev/null)
WT_AT="${WT_TOP}（分支 feat/x，HEAD ${WT_HEAD}，未提交的檔案 0 個）"
_assert_eq           "在 worktree 裡審自己的檔：exit 0"       "$RC" "0"
_assert_contains     "輸出標明目錄、分支與 HEAD"              "$OUT" "[CODEX 審查位置] $WT_AT"
_assert_eq           "紀錄檔的最後一行就是它"                 "$(_review_file | tail -n 1)" "[CODEX 審查位置] $WT_AT"
_assert_contains     "能讀 repo 時把位置告訴 codex"           "$STDIN" "你的工作目錄是 $WT_AT"

echo dirty >> "$WT/tracked.txt"
_new_case "$REVIEW_SRC" codex-cowork
_run_in "$WT" "$CASE_SCRIPT" "p" "$WT/tracked.txt"
STDIN=$(cat "$FAKE_LOG_DIR/stdin.txt" 2>/dev/null)
_assert_eq           "lockdown 照常送出：exit 0"              "$RC" "0"
_assert_contains     "lockdown 照常送出：codex 收到附檔"      "$STDIN" "dirty"
_assert_not_contains "lockdown 時不提工作目錄"                "$STDIN" "你的工作目錄是"
_assert_contains     "有未提交的修改時標出數量"               "$OUT" "未提交的檔案 1 個"
(cd "$WT" && git checkout -q tracked.txt)

_new_case "$REVIEW_SRC" codex-cowork
_run_in "$WT_MAIN" "$CASE_SCRIPT" "p" "$WT/tracked.txt"
_assert_eq           "人在主目錄、附 worktree 的檔：exit 1"   "$RC" "1"
_assert_contains     "說明檔案屬於哪一份工作目錄"             "$OUT" "屬於另一份工作目錄 $WT_TOP"
_assert_not_called   "位置不符時不呼叫 codex"

_new_case "$REVIEW_SRC" codex-cowork
_run_in "$WT" "$CASE_SCRIPT" "p" "$WT/tracked.txt" "$WT_MAIN/tracked.txt"
_assert_eq           "人在 worktree、附主目錄的檔：exit 1"    "$RC" "1"
_assert_contains     "反方向也說明屬於哪一份"                 "$OUT" "屬於另一份工作目錄 $MAIN_TOP"
_assert_not_called   "反方向也不呼叫 codex"

# 繼承來的 git 環境變數會讓 git 看別的 repo 或別的 index
_new_case "$REVIEW_SRC" codex-cowork
GIT_DIR="$WT_MAIN/.git" _run_in "$WT" "$CASE_SCRIPT" "p" "$WT_MAIN/sub/deep.txt"
_assert_eq           "GIT_DIR 指到主目錄時照樣擋：exit 1"     "$RC" "1"
_assert_contains     "GIT_DIR 指到主目錄時照樣擋：說明原因"   "$OUT" "屬於另一份工作目錄 $MAIN_TOP"
_new_case "$REVIEW_SRC" codex-cowork
GIT_DIR="$WT_MAIN/.git" GIT_INDEX_FILE=/dev/null _run_in "$WT" "$CASE_SCRIPT" "p" "$WT/tracked.txt"
_assert_contains     "位置照實際目錄印，不受環境變數影響"     "$OUT" "[CODEX 審查位置] $WT_AT"
_assert_contains     "codex 自己下的 git 也不受影響"           "$(cat "$FAKE_LOG_DIR/env.txt")" "GIT_DIR=<unset>"

# CDPATH 有值時 cd 會多印一行，同一個 repo 就比對不起來
_new_case "$REVIEW_SRC" codex-cowork
CDPATH=. _run_in "$WT_MAIN" "$CASE_SCRIPT" "p" "$WT/tracked.txt"
_assert_eq           "有設 CDPATH 時照樣擋：exit 1"           "$RC" "1"
_assert_not_called   "有設 CDPATH 時照樣擋：不呼叫 codex"

_new_case "$REVIEW_SRC" codex-cowork
_run_in "$WT" "$CASE_SCRIPT" "p" "$WT_MAIN/notes.md" "$WT_MAIN/[t]racked.txt" "$OTHER/tracked.txt" "$FIXTURE"
_assert_eq           "沒進版控的檔、別的 repo、repo 外的檔可以附" "$RC" "0"

(cd "$WT" && git checkout -q --detach)
_new_case "$REVIEW_SRC" codex-cowork
_run_in "$WT" "$CASE_SCRIPT" "p" "$WT/tracked.txt"
_assert_contains     "不在任何分支上"                         "$OUT" "（分支 無，HEAD ${WT_HEAD}，"
(cd "$WT" && git checkout -q feat/x)

_new_case "$REVIEW_SRC" codex-cowork
_run_in "$EMPTY" "$CASE_SCRIPT" "p" "$EMPTY/new.txt"
_assert_eq           "還沒有 commit 的 repo：exit 0"          "$RC" "0"
_assert_contains     "還沒有 commit 的 repo：照實印"          "$OUT" "HEAD 無，未提交的檔案 1 個）"

(cd "$WT" && git config status.showUntrackedFiles no && echo x > untracked.txt)
_new_case "$REVIEW_SRC" codex-cowork
_run_in "$WT" "$CASE_SCRIPT" "p" "$WT/tracked.txt"
_assert_contains     "設定把未追蹤的檔藏起來時照樣算"         "$OUT" "未提交的檔案 1 個"

echo broken > "$OTHER/.git/index"
_new_case "$REVIEW_SRC" codex-cowork
_run_in "$OTHER" "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_contains     "git status 失敗時不能印成 0 個"         "$OUT" "未提交的檔案數查不到）"

_new_case "$REVIEW_SRC" codex-cowork
CODEX_LOCKDOWN=0 _run_in "$TMP_ROOT" "$CASE_SCRIPT" "p" "$FIXTURE"
_assert_eq           "不在 git repo 裡照常執行"               "$RC" "0"
_assert_not_contains "不在 git repo 裡不印審查位置"           "$OUT" "審查位置"

_new_case "$IMPL_SRC" codex-cowork
_run_in "$WT_MAIN" "$CASE_SCRIPT" "p" "$WT" "$WT/tracked.txt"   # 審查模式會拒絕的附檔
_assert_eq           "implement 不受影響：exit 0"             "$RC" "0"
_assert_contains     "implement 不受影響：codex 收到附檔"     "$(cat "$FAKE_LOG_DIR/stdin.txt" 2>/dev/null)" "changed"
_assert_not_contains "implement 不受影響：不印審查位置"       "$OUT" "審查位置"

# ---------- 匯總 ----------

printf '\n========================================\n'
printf '通過 %d／失敗 %d\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
    printf '失敗案例：%s\n' "$FAILED_NAMES"
    exit 1
fi
printf '全部通過。\n'
exit 0
