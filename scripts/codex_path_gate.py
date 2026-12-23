#!/usr/bin/env python3
"""Codex 的路徑範圍檢查——只看已登錄工具的已登錄路徑欄位。

## 這是什麼，不是什麼

**不是安全邊界。** 它降低「意外或被誘導的越界讀取」，僅此而已。三個理由：

1. **Bash 通道完全不管。** 一般讀檔走 `tool_name="Bash"`，由 `~/.codex/hooks.json`
   既有的 `^Bash$` safety_guard 負責。而靠解析命令字串攔截讀取路徑本來就不是邊界——
   2026-09-10 實測，模型被擋後會積極換路，單一任務內試了 7 種（`sed`／`awk`／`cat`／
   `node -e fs.readFileSync`…）。想讀外部檔案的模型隨時能繞過本檔。
2. **codex 的 PreToolUse hook 是 fail-open 的。** hook 崩潰、逾時、輸出格式不對，
   codex 都會放行，而且沒有任何警告。
3. **本檔住在 workspace-write 可及的範圍內。** 實作模式在 `~/.claude` 工作時
   可以改寫它，之後的 hook 呼叫就執行改後的版本。

它補的是一個具體、已實測的洞：`view_image` 帶 `path` 參數、走非 Bash 通道，
`--sandbox read-only` 不管它（官方說明就寫著那個旗標管的是 model-generated
**shell commands**），實測它能讀出 workspace 外的 PNG 並描述內容。

## 為什麼是「白名單工具＋白名單欄位」而不是通用掃描

早期版本攤平整個 `tool_input` 找路徑，然後在「誤擋正常程式碼」與「被編碼繞過」之間
反覆橫跳了四輪：`edit_file(old_str="/api/v1/query")` 被擋死、`write_file` 寫入開頭是
`// Copyright` 的 C 檔被擋死、`file://127.0.0.1/...` 被拼進 root 而放行、
`%00` 讓 realpath 拋錯被吞掉而放行。根因是在半結構化 JSON 裡沒有可靠的方法
區分「這是路徑」與「這是資料」。

所以現在只檢查**明確登錄**的 (工具, 欄位)。未登錄的一律放行——
那是 fail-open，但它是**誠實的** fail-open：範圍寫在 GUARDED 裡，看得見。
新的路徑型工具出現時要手動登錄；漏了就是漏了，不會有「以為擋住了」的假象。

## 作用範圍

只在 `CODEX_COWORK_PATH_GATE=1` 時生效（由 codex_exec_core.sh 設定），
所以互動使用 codex 不受影響。判斷基準優先用 `CODEX_COWORK_WORKSPACE_ROOT`
（核心明確傳入），退而求其次才用 payload 的 `cwd`。

## 輸出格式

PreToolUse 的 deny **必須**是 `hookSpecificOutput` + `permissionDecision`；
用成 PermissionRequest 的 `{"decision": {...}}` 會被 codex 判為 hook 失敗並放行。
擋成功時 codex 顯示 `hook: PreToolUse Blocked`——驗證閘門有效請看這個字串，
不要看到 `hook:` 就以為擋住了（`Failed` 也會印 `hook:`，而那是放行）。
"""

import json
import os
import sys
import urllib.parse

# (工具名 → 該工具的路徑欄位)。只有這裡列出的組合會被檢查。
# 新增前請確認該欄位**只承載路徑**——放進會同時帶內容的欄位就會誤擋正常操作。
GUARDED = {
    "view_image": ("path",),
    "read_file": ("path", "file_path", "filepath"),
}


def _to_local_path(value: str) -> str | None:
    """把欄位值轉成本機路徑；轉不出來就回 None（放行）。

    `os.sep` 是一個刻意的回傳值：代表「這是一個可疑但無法定位的目標」，
    交給後面的範圍判斷擋下——檔案系統根必然不在任何 workspace 內。
    """
    if not value:
        return None
    if "\x00" in value:
        return os.sep          # NUL 一律當可疑，不讓 realpath 拋錯被吞掉

    if value.lower().startswith("file:"):
        rest = value[5:]
        if rest.startswith("//"):
            rest = rest[2:]
            if rest.lower().startswith("localhost/"):
                rest = rest[len("localhost"):]
            elif not rest.startswith("/"):
                return os.sep  # file://host/... 不是本機路徑，但也不該被當相對路徑
        if not rest.startswith("/"):
            rest = "/" + rest
        # **Windows 的 file:///C:/... 要把開頭那個斜線拿掉。**
        # 不拿掉的話 `/C:/Users/...` 會被 realpath 解成畸形路徑，
        # workspace 內的合法 URI 一律被誤擋（2026-09-13 實測，兩位審查者都指出）。
        if (os.name == "nt" and len(rest) >= 3 and rest[0] == "/"
                and rest[1].isalpha() and rest[2] == ":"):
            rest = rest[1:]
        for sep in ("?", "#"):
            idx = rest.find(sep)
            if idx != -1:
                rest = rest[:idx]
        try:
            rest = urllib.parse.unquote(rest)
        except Exception:  # noqa: BLE001
            return os.sep
        if "\x00" in rest:     # unquote 之後才冒出來的 %00
            return os.sep
        value = rest

    if value.startswith("~"):
        value = os.path.expanduser(value)

    # drive-relative（`C:foo`）解析時要看**那個磁碟機當下的工作目錄**，
    # 而 hook 行程根本不知道那是什麼。os.path.isabs 對它回 False，
    # 於是它會被 join 進 root 而放行——目標其實可能在任何地方（codex 審查指出）。
    # **限定 Windows**：POSIX 上冒號是合法檔名字元，`a:diagram.png` 會被誤殺（agy 指出）。
    # 裸的 `C:` 也算 drive-relative——rest 為空時舊寫法會漏掉它（codex 指出）。
    if os.name == "nt" and len(value) >= 2 and value[1] == ":" and value[0].isalpha():
        rest = value[2:]
        if not rest or rest[0] not in ("/", os.sep):
            return os.sep          # 無法定位 → 交給範圍判斷擋下

    # process-relative 的 fd 路徑在 hook 行程裡指向別的東西，檢查它毫無意義。
    for prefix in ("/proc/self/fd", "/proc/thread-self/fd", "/dev/fd"):
        if value == prefix or value.startswith(prefix + "/"):
            return os.sep
    return value


def _outside(value: str, root: str) -> bool:
    """這個路徑欄位是否指向 workspace 之外。

    相對路徑相對 **workspace root** 解析，不是 hook 行程自己的 cwd。
    不論目標存不存在都判斷——這是明確的路徑欄位，沒有「可能只是普通字串」的餘地，
    而寫入型工具的目標本來就還不存在。
    """
    candidate = _to_local_path(value)
    if candidate is None:
        return False
    try:
        if not os.path.isabs(candidate):
            candidate = os.path.join(root, candidate)
        resolved = os.path.realpath(candidate)
        root_real = os.path.realpath(root)
    except (ValueError, OSError):
        return True
    try:
        return os.path.commonpath([resolved, root_real]) != root_real
    except (ValueError, OSError):
        return True            # 不同磁碟機或無法比較 → 當作在外面


def _deny(reason: str) -> dict:
    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": reason,
        }
    }


def decide(payload: dict) -> dict | None:
    """回傳 deny 物件，或 None 表示不干預。與 main() 分開以便測試。"""
    if os.environ.get("CODEX_COWORK_PATH_GATE") != "1":
        return None

    fields = GUARDED.get(payload.get("tool_name") or "")
    if not fields:
        return None            # 未登錄的工具一律放行，見檔頭

    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict):
        return None

    values = [tool_input.get(f) for f in fields]
    values = [v for v in values if isinstance(v, str) and v]
    if not values:
        return None

    root = os.environ.get("CODEX_COWORK_WORKSPACE_ROOT") or payload.get("cwd")
    if not isinstance(root, str) or not root:
        return _deny("codex-path-gate: 拿不到 workspace 根目錄，無法判斷範圍")

    for value in values:
        if _outside(value, root):
            return _deny(
                "codex-path-gate: %s 嘗試存取 workspace 之外的路徑：%s（workspace=%s）。"
                "審查所需內容請由呼叫端內嵌傳入。"
                % (payload.get("tool_name"), value, root))
    return None


def main() -> int:
    try:
        # **以位元組讀取再明確解 UTF-8。** codex 是原生程式，寫進來的是 UTF-8；
        # 而 sys.stdin.read() 走的是 locale 解碼（本機 cp950）。兩者不一致的後果
        # 實測不是拋例外（cp950 解 UTF-8 多半解成亂碼），而是**路徑比對失準**：
        # workspace root 含非 ASCII 時，root 來自 os.environ（OS 的 Unicode API，正確），
        # 路徑卻來自 stdin（亂碼），於是 workspace 內的合法檔案一律被判成在外面
        # ——閘門從「擋越界」變成「全擋」（2026-09-13 實測，兩位審查者都指出）。
        # errors=replace 而不是 strict：解不出來時仍要能做出判斷，
        # 而亂碼路徑必然對不上 root，落在 deny 這一側，是安全的方向。
        raw = sys.stdin.buffer.read(8 * 1024 * 1024).decode("utf-8", "replace")
        payload = json.loads(raw) if raw.strip() else {}
        result = decide(payload) if isinstance(payload, dict) else None
        if result is not None:
            # **不能用 ensure_ascii=False。** 理由不是美觀：deny 的理由帶中文，
            # 在 cp950 locale 下會以 cp950 位元組輸出，而讀這段 stdout 的 codex 要 UTF-8，
            # 解不開就判成 hook 失敗並**放行**——閘門看起來裝好了卻從未擋下任何東西
            # （2026-09-13 由 e2e 測試抓到：codex 顯示 hook: PreToolUse Failed）。
            # 預設的 ensure_ascii=True 會把非 ASCII 轉成 \uXXXX，任何 locale 都是純 ASCII 位元組。
            print(json.dumps(result, separators=(",", ":")))
    except Exception:
        # 閘門自身絕不製造重試迴圈。這裡放行——與檔頭「不是安全邊界」一致：
        # 真要 fail-closed，前提是它擋得住所有通道，而它擋不住 Bash。
        return 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
