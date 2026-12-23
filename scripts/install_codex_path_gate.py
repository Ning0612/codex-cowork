#!/usr/bin/env python3
"""把 codex 路徑範圍閘門裝進 codex 的全域 hook 設定（`$CODEX_HOME/hooks.json`）。

冪等；會先備份；`--uninstall` 可完整移除；`--check` 只回報狀態不修改。

## 它加了什麼

在 `PreToolUse` 陣列加入一個 `matcher: ".*"` 的項目，指向 `codex_path_gate.py`，
並帶 `owner: "claude-codex-path-gate"` 供本腳本識別與移除。
**既有的 hook（safety_guard、herdr 等）原樣保留**——本腳本只增刪自己那一項。

matcher 用 `.*` 而非列舉工具名是刻意的：列舉的話下一個新增的路徑型工具預設就是漏的，
`view_image` 正是這樣漏掉的（見 codex_path_gate.py 的檔頭）。

## 裝了還不夠：hook 需要 trust 才會執行

2026-09-10 實測：**未受 trust 的 hook 在 `codex exec` 下被靜默略過**，沒有任何警告。
`owner` 欄位不構成 trust。**hook 需要 codex 的 persisted trust 才會執行**，
由使用者在 codex 裡逐一核可（`/hooks` 看得到 Installed／Active）。

**2026-09-14 更正**：本檔一度寫著「沒有建立 persisted trust 的 CLI，所以呼叫端必須傳
`--dangerously-bypass-hook-trust`」。後半句是錯的——使用者核可後，不帶旗標實測仍看到
`hook: PreToolUse Blocked`。那個旗標已從 codex_exec_core.sh 移除，
連同為了圈住它作用範圍而做的一整套隔離 CODEX_HOME。

同一個實測還顯示：**在加上該旗標之前，既有的 safety_guard 破壞性指令攔截同樣沒有生效**
（`git reset --hard` 實際執行成功）。所以這個旗標不只讓本閘門生效，也修復了那道既有防護。
"""

from __future__ import annotations   # 舊版 python 也要跑得到下面「需要 3.11」的提示

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

OWNER = "claude-codex-path-gate"
MATCHER = ".*"
GATE_FILENAME = "codex_path_gate.py"


def gate_path() -> str:
    """閘門腳本的**實體**路徑。

    skill 可能同時連結到 ~/.claude/skills 與 ~/.codex/skills。照呼叫時的路徑組，
    兩個入口會得到兩條不同的 command，互相把對方判成未安裝，而且每換一次都要重新核可。
    """
    return os.path.join(os.path.dirname(os.path.realpath(__file__)), GATE_FILENAME)


def record_interpreter() -> None:
    """還沒有直譯器紀錄時，記下使用者拿來跑安裝的這一支；已有而且能用（3.11 以上）的就不動。

    只在安裝時寫：這是使用者親手指定的，不是從 PATH 猜的。閘門與 probe 之後都只認這個絕對路徑。
    """
    record = os.path.join(os.path.expanduser("~"), ".claude", ".python-interpreter")
    try:
        with open(record, encoding="utf-8") as fh:
            cand = fh.readline().strip()
        if os.path.isabs(cand) and len(_no_space(cand).split()) == 1 and subprocess.run(
                [cand, "-c", "import tomllib"], capture_output=True, timeout=30).returncode == 0:
            return
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    if sys.version_info < (3, 11):
        raise SystemExit("ERROR: 需要 Python 3.11 以上（讀 codex 的 config.toml 要用 tomllib），目前是 %s"
                         % sys.version.split()[0])
    if sys.prefix != sys.base_prefix:
        raise SystemExit("ERROR: 請用系統的 python 執行安裝，不要用虛擬環境的（環境刪掉後閘門就跑不起來）")
    # 與 hook_entry 同一條規則：Windows 先試 8.3 短檔名，還是有空白才拒絕
    if len(_no_space(sys.executable or "").split()) != 1:
        raise SystemExit("ERROR: python 的路徑是空的或含空白，hook 無法使用：%r" % sys.executable)
    os.makedirs(os.path.dirname(record), exist_ok=True)
    tmp = "%s.%d.tmp" % (record, os.getpid())
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(sys.executable + "\n")
    os.replace(tmp, record)
    print("已記下 python 直譯器：%s（%s）" % (sys.executable, record))


def interpreter() -> str:
    """只認安裝時記下的絕對路徑，沒有 PATH fallback。

    安全檢查若從 PATH 找直譯器，PATH 前置一個假的 python3 就能讓閘門變成 no-op。
    與 agy 的 install_readonly_gate.py 同一條規則。
    """
    record = os.path.join(os.path.expanduser("~"), ".claude", ".python-interpreter")
    if os.path.isfile(record):
        with open(record, encoding="utf-8") as fh:
            cand = fh.readline().strip()
        if os.path.isabs(cand) and os.access(cand, os.X_OK):
            return cand
    raise SystemExit(
        "拿不到可信的 python 直譯器（%s 缺失或無效）。\n"
        "安全檢查刻意不從 PATH 找——那條路可被假 python 攔截。\n"
        "請用系統的 python3 重跑安裝：python3 %s" % (record, os.path.abspath(__file__))
    )


def hooks_file() -> str:
    home = os.environ.get("CODEX_HOME") or os.path.join(os.path.expanduser("~"), ".codex")
    return os.path.join(home, "hooks.json")


def load(path: str) -> dict:
    if not os.path.isfile(path):
        return {}
    with open(path, encoding="utf-8") as fh:
        text = fh.read().strip()
    return json.loads(text) if text else {}


def _no_space(path: str) -> str:
    """回傳一個不含空白的等價路徑，拿不到就原樣回傳。

    codex 用空白切 command 字串，所以帶空白的路徑無法用引號保護（見 hook_entry）。
    Windows 的 8.3 短檔名是唯一的繞法；非 Windows 或取不到時原樣返回，由呼叫端處理。
    """
    # **任何空白都算**，不只 ASCII 空格：codex 以空白切分，而 str.split() 的「空白」
    # 含 tab、換行與 NBSP 等 Unicode 空白（codex 審查指出）。
    if os.name != "nt" or len(path.split()) <= 1:
        return path
    try:
        import ctypes

        # GetShortPathNameW 回傳「所需長度」：大於 buffer 時要重新配置再呼叫一次，
        # 否則拿到的是截斷結果而我們會誤以為成功（Windows 文件明載）。
        buf = ctypes.create_unicode_buffer(600)
        n = ctypes.windll.kernel32.GetShortPathNameW(path, buf, len(buf))
        if n > len(buf):
            buf = ctypes.create_unicode_buffer(n + 1)
            n = ctypes.windll.kernel32.GetShortPathNameW(path, buf, len(buf))
        if 0 < n < len(buf) and len(buf.value.split()) <= 1:
            return buf.value
    except Exception:  # noqa: BLE001
        pass
    return path


def hook_entry() -> dict:
    """只回傳**單一 hook 物件**——掛在哪個 entry 由 main() 決定。

    **command 不加引號。** codex 不對它做 shell 解析，引號會連同路徑一起被當成
    執行檔名，行程根本起不來，而 codex 只顯示 `hook: PreToolUse Failed` 然後放行
    ——閘門看起來裝好了卻從未執行（2026-09-13 端到端實測；同檔的 safety_guard
    用的也是無引號形式，那支確實會動）。
    """
    py, gate = _no_space(interpreter()), _no_space(gate_path())
    for label, value in (("python 直譯器", py), ("閘門腳本", gate)):
        if len(value.split()) > 1:
            raise SystemExit(
                "ERROR: %s 的路徑含空白且取不到 8.3 短檔名：%s\n"
                "codex 用空白切 hook command，無法用引號保護——"
                "裝下去會是一條不會執行的設定，因此拒絕安裝。\n"
                "請把它放到不含空白的路徑，或啟用該磁碟區的 8.3 檔名支援。" % (label, value))
    return {
        "owner": OWNER,
        "type": "command",
        "command": "%s %s" % (py, gate),
        "timeout": 5,
        "statusMessage": "檢查路徑範圍…",
    }


def _registered_command(pre: list, found: list) -> str:
    """取出已註冊的那條 command（供 --check 與目前環境比對）。"""
    for i, j in found:
        hook = pre[i]["hooks"][j]
        if isinstance(hook, dict):
            return str(hook.get("command"))
    return ""


def is_ours(hook: object) -> bool:
    """判斷單一 **hook 物件**是不是本閘門的。

    早期版本判斷的是整個 matcher entry：只要 entry 裡任一 hook 是我們的，
    更新時就整個 entry 覆寫、卸載時就整個 entry 彈出——同 entry 底下第三方的 hook
    會一起被摧毀，與「其餘 hook 不動」的承諾相反（2026-09-10 兩位審查者都指出）。
    """
    return isinstance(hook, dict) and hook.get("owner") == OWNER


class _HooksLock:
    """跨行程鎖，涵蓋 load → modify → write 全程。

    為什麼原子寫入還不夠：`_write_atomic` 只保證「不會留下半個檔案」。
    兩個行程各讀一份快照、各改各的，後寫者會把前者的變更整個蓋掉——
    檔案本身完好，內容卻少了一個 hook，而雙方都回報成功（codex 2026-09-13 指出）。

    用 O_CREAT|O_EXCL 建鎖檔：那是檔案系統層級的原子操作，不需要額外依賴。
    鎖檔裡寫 pid 與時間，**逾齡視為死鎖並接管**——不這樣做的話，
    一次當機就會讓之後所有安裝永遠卡住，那比它要防的問題更糟。
    """

    STALE_SECONDS = 60.0

    def __init__(self, target: str, timeout: float = 10.0) -> None:
        self.path = target + ".lock"
        self.timeout = timeout
        self.fd = None

    def __enter__(self):
        deadline = time.time() + self.timeout
        while True:
            try:
                os.makedirs(os.path.dirname(self.path) or ".", exist_ok=True)
                self.fd = os.open(self.path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
                os.write(self.fd, ("%d %f\n" % (os.getpid(), time.time())).encode())
                return self
            except FileExistsError:
                age = None
                try:
                    age = time.time() - os.path.getmtime(self.path)
                except OSError:
                    pass
                if age is not None and age > self.STALE_SECONDS:
                    print("[GATE] ⚠️  鎖檔已逾齡 %.0f 秒，視為殘留並接管：%s"
                          % (age, self.path))
                    try:
                        os.remove(self.path)
                    except OSError:
                        pass
                    continue
                if time.time() >= deadline:
                    raise SystemExit(
                        "ERROR: 取不到 hooks.json 的寫入鎖（%s）。\n"
                        "另一個安裝／移除程序可能正在執行；請稍候重試。\n"
                        "確定沒有其他程序時，手動刪除該鎖檔即可。" % self.path)
                time.sleep(0.1)

    def __exit__(self, *exc) -> None:
        if self.fd is not None:
            try:
                os.close(self.fd)
            finally:
                try:
                    os.remove(self.path)
                except OSError:
                    pass
        return None


def _write_atomic(path: str, data: dict) -> None:
    """先寫暫存檔再 os.replace——直接 open(path,"w") 在寫入中斷時會留下截斷的 hooks.json，
    而那個檔案壞掉會讓 codex 的所有 hook 一起失效。"""
    directory = os.path.dirname(path) or "."
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".hooks.json.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, ensure_ascii=False, indent=2)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        if os.path.islink(path):          # main() 檢查之後才被換成連結
            raise SystemExit("ERROR: %s 在安裝途中變成連結，沒有修改" % path)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _copy_private(src, dst) -> None:
    """備份一律只給本人讀寫（0600），不會比原檔寬。"""
    with open(src, "rb") as fh:
        content = fh.read()
    with os.fdopen(os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as fh:
        fh.write(content)


def _backup(path: str) -> str | None:
    """備份檔名精確到微秒並避開既有檔名，避免同秒內連續操作互相覆寫。"""
    if not os.path.isfile(path):
        return None
    base = "%s.bak.%s" % (path, time.strftime("%Y%m%d_%H%M%S"))
    candidate = base
    n = 0
    while os.path.exists(candidate):
        n += 1
        candidate = "%s_%d" % (base, n)
    _copy_private(path, candidate)
    return candidate


def _find_ours(pre: list) -> list:
    """回傳 (entry index, hook index) 清單。"""
    found = []
    for i, item in enumerate(pre):
        if not isinstance(item, dict):
            continue
        hooks = item.get("hooks")
        if not isinstance(hooks, list):
            continue
        for j, hook in enumerate(hooks):
            if is_ours(hook):
                found.append((i, j))
    return found


def _trust_state(cfg_path: str) -> dict:
    """讀出 config.toml 的 [hooks.state]。用 tomllib，不要自己解析。

    手寫解析會在引號形式、行內表、多行值上誤判，而誤判的方向是「看起來沒問題」
    （2026-09-14 審查指出）。tomllib 是 3.11+ 標準庫；更舊的直譯器回 None，
    由呼叫端當成「無法確認」處理——不是「沒問題」。
    """
    try:
        import tomllib
    except ImportError:
        return None
    try:
        with open(cfg_path, "rb") as fh:
            return (tomllib.load(fh).get("hooks") or {}).get("state") or {}
    except (OSError, ValueError):
        return None


# 基準檔位置可由 `CODEX_GATE_SEEN_FILE` 改寫——**給測試用的隔離出口**。
# 沒有它的話，用拋棄式 hooks.json 的 fixture 會把死資料寫進使用者真正的基準檔
# （2026-09-14 發現測試一直在汙染生產狀態）。生產路徑不設它，走預設。
SEEN_FILE = (os.environ.get("CODEX_GATE_SEEN_FILE")
             or os.path.join(os.path.expanduser("~"), ".claude", ".gate-trust-seen"))


def _entry_fingerprint(hooks_path: str, i: int, j: int) -> str:
    """閘門那一項的內容指紋。變了就代表 codex 的 trusted_hash 幾乎必然對不上。"""
    try:
        with open(hooks_path, encoding="utf-8") as fh:
            hook = json.load(fh)["hooks"]["PreToolUse"][i]["hooks"][j]
        return hashlib.sha256(
            json.dumps(hook, sort_keys=True).encode("utf-8")).hexdigest()
    except (OSError, ValueError, KeyError, IndexError, TypeError):
        return ""


def _unlink_quietly(path: str) -> None:
    """刪不掉就算了——這裡是例外處理路徑，再拋一個例外只會蓋掉真正的原因。"""
    try:
        os.unlink(path)
    except OSError:
        pass


def _save_seen(all_seen: dict, seen_dir: str) -> None:
    """原子寫回基準檔。呼叫端要先拿到 SEEN_FILE 的鎖；寫不進去會拋 OSError。"""
    # 暫存檔名要唯一：固定的 `.tmp` 會被同時執行的另一個行程蓋掉。
    # 同目錄建檔是 os.replace 原子性的前提（跨磁碟區會退化成複製）。
    fd, tmp = tempfile.mkstemp(dir=seen_dir,
                               prefix=os.path.basename(SEEN_FILE) + ".")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(all_seen, fh)
    except BaseException:
        # **fd 要先關再刪。** os.fdopen 若在接手前就失敗，fd 仍開著，
        # 而 Windows 不准刪除被開啟的檔案——os.unlink 會拋 PermissionError
        # 被吃掉，暫存檔就成了清不掉的孤兒（2026-09-14 審查指出）。
        try:
            os.close(fd)
        except OSError:
            pass
        _unlink_quietly(tmp)
        raise
    try:
        os.replace(tmp, SEEN_FILE)
    except BaseException:
        _unlink_quietly(tmp)
        raise


def _trust_entry(state: dict, hooks_path: str, i: int, j: int):
    """config.toml 裡這個位置的信任項目；沒有就回 None。

    安裝器記「待核可」與 probe 判斷都用這一支：各查各的，遇到只差大小寫或斜線的
    重複鍵時會取到不同筆，把舊核可看成新的。
    """
    norm = {os.path.normcase(str(k).replace("/", os.sep)): v for k, v in state.items()}
    key = "%s:pre_tool_use:%d:%d" % (hooks_path, i, j)
    return norm.get(os.path.normcase(key.replace("/", os.sep)))


def _codex_hash(state: dict, hooks_path: str, i: int, j: int) -> str:
    """codex 為這個位置記下的 trusted_hash；沒有、停用或格式不對都回空字串。"""
    entry = _trust_entry(state, hooks_path, i, j)
    if not isinstance(entry, dict) or entry.get("enabled") is False:
        return ""
    value = entry.get("trusted_hash")
    return value if isinstance(value, str) and value.strip() else ""


def _update_seen(hooks_path: str, slots: list, record) -> None:
    """在鎖內更新基準檔。record(舊紀錄, i, j, 雜湊) 回傳新的指紋，回 None 表示不動。

    沒有 trusted_hash 的位置略過：codex 本來就不會執行，probe 自己會回 3。
    寫不進去會拋 OSError，搶不到鎖會拋 SystemExit——由呼叫端決定要不要繼續。
    """
    cfg = os.path.join(os.path.dirname(hooks_path), "config.toml")
    state = _trust_state(cfg)
    if state is None:
        if os.path.exists(cfg):     # 讀不到不等於沒有核可：不能當成「沒東西要記」就放行
            raise OSError("讀不到或解析不了 %s（需要 Python 3.11 以上的 tomllib）" % cfg)
        state = {}
    hashes = {s: _codex_hash(state, hooks_path, *s) for s in slots}
    if not any(hashes.values()):
        return
    cur_path = os.path.normcase(os.path.realpath(hooks_path))
    seen_dir = os.path.dirname(SEEN_FILE) or "."
    os.makedirs(seen_dir, exist_ok=True)
    with _HooksLock(SEEN_FILE, timeout=2.0):
        all_seen = {}
        if os.path.exists(SEEN_FILE):
            try:
                with open(SEEN_FILE, encoding="utf-8") as fh:
                    loaded = json.load(fh)
                all_seen = loaded if isinstance(loaded, dict) else {}
            except ValueError:
                pass
        changed = False
        for (i, j), now_hash in hashes.items():
            if not now_hash:
                continue
            slot = "%s:%d:%d" % (cur_path, i, j)
            rec = all_seen.get(slot)
            fp = record(rec if isinstance(rec, dict) else {}, i, j, now_hash)
            if fp:
                all_seen[slot] = {"fingerprint": fp, "trusted_hash": now_hash,
                                  "hooks_path": cur_path}
                changed = True
        if changed:
            _save_seen(all_seen, seen_dir)


def _note_unapproved(hooks_path: str, pre: list) -> bool:
    """**寫 hooks.json 之前**先記下：目前的 trusted_hash 還不是核可新內容。成功才回 True。

    不記的話，沒有基準檔的機器（或閘門落在別的 hook 用過的位置）會把舊的 trusted_hash
    當成對新內容的核可：第一次 probe 回 5、第二次回 0，而 codex 其實略過了閘門
    （2026-12-24 兩位審查者都指出）。順序也不能反：先發布新內容的話，同時在跑的 probe
    會搶先把「新內容＋舊雜湊」存成基準；而寫不進基準卻回報成功，重跑又會因內容相同而直接返回。

    同一個位置、同一個雜湊已經有紀錄時不覆寫：那筆記的是 probe 看過、對得上的內容，
    蓋掉的話，改回原內容（不需要重新核可）會被一直擋著。沒有紀錄就是來源不明，一律當待確認，
    誤擋時由使用者看過 /hooks 後用 --confirm-trust 解除。
    """
    def record(rec, _i, _j, now_hash):
        known = rec.get("fingerprint") and rec.get("trusted_hash") == now_hash
        return None if known else "unapproved"
    try:
        _update_seen(hooks_path, _find_ours(pre), record)
        return True
    except (OSError, SystemExit) as exc:
        print("ERROR: 寫不進 %s（%s）。\nhooks.json 沒有修改；排除後重跑。" % (SEEN_FILE, exc),
              file=sys.stderr)
        return False


def _confirm_trust(hooks_path: str, found: list) -> int:
    """使用者親眼看過 /hooks 之後，把目前內容記成已核可的基準。"""
    state = _trust_state(os.path.join(os.path.dirname(hooks_path), "config.toml")) or {}
    if len(found) != 1 or not _codex_hash(state, hooks_path, *found[0]):
        print("ERROR: codex 沒有這個閘門的核可紀錄（或裝了不只一份）。先到 codex 用 /hooks 核可。",
              file=sys.stderr)
        return 1
    try:
        _update_seen(hooks_path, found,
                     lambda _rec, i, j, _hash: _entry_fingerprint(hooks_path, i, j))
    except (OSError, SystemExit) as exc:
        print("ERROR: 寫不進 %s（%s）" % (SEEN_FILE, exc), file=sys.stderr)
        return 1
    print("已把目前的閘門內容記為核可過。")
    return 0


def _neighbours(pre: list) -> list:
    """其他 hook 的位置與內容，依出現順序。codex 用位置認核可，位置變了就要重新核可。"""
    return [((i, j), h) for i, item in enumerate(pre)
            if isinstance(item, dict) and isinstance(item.get("hooks"), list)
            for j, h in enumerate(item["hooks"]) if not is_ours(h)]


def _warn_moved(before: list, after: list) -> None:
    moved = [(a, b, h) for (a, h), (b, _) in zip(before, after) if a != b]
    if not moved:
        return
    print("[GATE] ⚠️  下列其他 hook 的位置變了，codex 會靜默略過它們，直到你用 /hooks 重新核可：")
    for a, b, h in moved:
        name = (h.get("owner") or h.get("command")) if isinstance(h, dict) else h
        print("  %d:%d → %d:%d  %s" % (a + b + (str(name)[:100],)))
    sys.stdout.flush()      # 輸出被導向時會留在緩衝區，接下來就要改檔了


def _is_legacy_record(rec) -> bool:
    """升級前寫下的紀錄：沒有 `hooks_path` 欄位。

    **不從鍵去猜。** 早期版本看鍵有沒有 `:<i>:<j>` 尾巴，但 POSIX 路徑本身就可能
    以 `:1:2` 結尾——`_slot_path` 的註解早就寫了這件事，而緊鄰的這個函式卻照樣在猜
    （2026-09-14 審查指出前後不一致）。欄位在不在是精確的，不需要啟發式。
    """
    return not (isinstance(rec, dict) and isinstance(rec.get("hooks_path"), str))


def _slot_path(key: str, rec) -> str:
    """這筆紀錄對應的 hooks.json 路徑。

    新紀錄自帶 `hooks_path`。舊紀錄的鍵**本來就是純路徑**，直接用它——
    這樣完全不必解析鍵，也就沒有「路徑以 `:1:2` 結尾」那個歧義。
    """
    if isinstance(rec, dict) and isinstance(rec.get("hooks_path"), str):
        return rec["hooks_path"]
    return key


def _fingerprint_check(hooks_path: str, entry: dict, i: int, j: int,
                       sole: bool = True, fp: str | None = None) -> tuple:
    """閘門內容變過、而且沒有重新核可過 → 回報。回傳 (訊息, 問題, 偵測降級原因)。

    判準的兩個訊號**都取自被判斷的對象本身**：
      - 內容指紋：閘門那一項的 JSON 指紋，實質改寫才會變（`touch` 不會）。
      - `trusted_hash`：codex 重新核可時會寫入新值。
    內容變了而雜湊沒變，就是「改過但沒重新核可」。

    早期版本用 config.toml 的 mtime 當「重新核可」的證據——任何無關的寫入
    （改別的設定、編輯器碰一下、原子替換）都會冒充成核可，反向則會誤擋
    （2026-09-14 審查指出）。時間不是證據，內容才是。

    仍然證明不了 `trusted_hash` 與現況相符（算法無法重現），所以這是必要條件不是保證。

    **第三個管道「降級」的存在理由**：基準讀不到或寫不進去時，這套偵測就失效了，
    但那不等於「閘門不會執行」——把它算成問題會讓每台新機器的第一次執行都被擋，
    而被擋的人只會去設 `CODEX_GATE_REQUIRE_TRUST=0`，反而更糟。可是沿用舊作法
    （只印一行、exit 照樣 0）又讓自動化分不出「驗過了」與「驗不了」
    ——同一個「檢查做了但不影響結果」的形狀（2026-09-14 審查列為 WARNING）。
    所以給它自己的出口：probe 回 5＝就緒但偵測降級，呼叫端警告後繼續。
    """
    if fp is None:
        fp = _entry_fingerprint(hooks_path, i, j)
    if not fp:
        # 連指紋都算不出來（hooks.json 讀不到或結構對不上）＝偵測失效，不是通過。
        return [], [], ["算不出閘門內容的指紋（hooks.json 讀不到或結構對不上）"]
    now_hash = str(entry.get("trusted_hash") or "")

    # **鍵要含 (i, j)。** 只用 hooks_path 的話，同一份設定裝了兩個閘門項目時，
    # 後者的基準會蓋掉前者；下次執行拿第一項的指紋去比第二項的紀錄，就會誤報
    # 「內容被改寫而未重新核可」——一個擋住正常流程又查不出所以然的假警報
    # （2026-09-14 審查指出）。函式本來就收了 i、j，只是沒用進鍵裡。
    slot = "%s:%d:%d" % (os.path.normcase(os.path.realpath(hooks_path)), i, j)

    # **整個 read-modify-write 要在鎖裡面。** mkstemp 解決的只是暫存檔撞名；
    # 兩個行程各讀一份快照、各改各的，後寫者仍會把前者的紀錄整個蓋掉
    # ——與 hooks.json 當初踩到的是同一個雷，所以沿用同一把鎖（2026-09-14 審查指出）。
    # 逾時設短並降級處理：基準只是改寫偵測的輔助，拿不到鎖不該讓整支 probe 死掉。
    # **目錄先確定，再搶鎖。** 鎖檔就放在基準檔旁邊，所以目錄不可用時
    # _HooksLock 會先炸，而它把 makedirs 的 FileExistsError 當成「鎖被佔著」，
    # 於是真正的原因（寫不進去）被換成「搶不到鎖」，還白等一輪逾時
    # （2026-09-14 由新測試抓到）。
    # `or "."` 不能省：CODEX_GATE_SEEN_FILE 給純檔名時 dirname 是空字串，
    # 而 Windows 的 os.makedirs("") 拋 FileNotFoundError。
    seen_dir = os.path.dirname(SEEN_FILE) or "."
    try:
        os.makedirs(seen_dir, exist_ok=True)
    except OSError as exc:
        return [], [], ["寫不進 %s（%s）——偵測不會自行恢復" % (SEEN_FILE, exc)]

    lock = _HooksLock(SEEN_FILE, timeout=2.0)
    try:
        lock.__enter__()
    except SystemExit:
        return [], [], ["取不到 %s 的寫入鎖（另一個程序正在寫）"
                        "——本次不更新基準，改寫偵測跟著失效" % SEEN_FILE]
    except OSError as exc:
        # **不只逾時。** 唯讀目錄下 makedirs(exist_ok=True) 會成功（目錄本來就在），
        # 而建鎖檔的 os.open 拋 PermissionError——只接 SystemExit 的話，這個例外
        # 一路逃到 probe，把「降級」變成 traceback 與 exit 1
        # （2026-09-14 實測重現；與本批 A0 是同一個形狀）。
        return [], [], ["建不了 %s 的鎖檔（%s）——本次不更新基準，改寫偵測跟著失效"
                        % (SEEN_FILE, exc)]
    try:
        cur_path = os.path.normcase(os.path.realpath(hooks_path))
        all_seen, load_failed = {}, False
        if os.path.exists(SEEN_FILE):
            try:
                with open(SEEN_FILE, encoding="utf-8") as fh:
                    loaded = json.load(fh)
                if isinstance(loaded, dict):
                    all_seen = loaded
                else:
                    # 合法 JSON 但不是表（例如 `[]`）也是毀損。早期版本靜靜換成空表，
                    # 於是它與「第一次執行」長得一模一樣（2026-09-14 審查指出）。
                    load_failed = True
            except (OSError, ValueError, TypeError):
                load_failed = True
        rec = all_seen.get(slot) if isinstance(all_seen.get(slot), dict) else {}
        adopted = False
        # **舊鍵要接手過來，不是丟掉。** 2026-09-14 把鍵從 `<路徑>` 改成
        # `<路徑>:<i>:<j>`；若只清掉舊鍵，升級當下就沒有基準可比，下一次走
        # 「首次執行」分支——等於白白放過一次改寫偵測的機會（審查列為 High）。
        # 舊格式一份設定只存一筆，所以它就是這個閘門的紀錄，直接沿用。
        # 條件是「**沒有可用的基準**」，不是「沒有紀錄」。殘缺的紀錄（是 dict、
        # truthy、卻沒有 fingerprint）也算「有紀錄」，於是接手被擋下，而清理照樣
        # 把舊鍵刪掉——接不到卻刪得掉，和本輪那條 High 是同一個縫
        # （2026-09-14 審查指出）。
        if not rec.get("fingerprint") and sole:
            # **只有單一閘門項目時才接手。** 舊格式一份設定只存一筆，而那一筆的指紋
            # 來自當時被檢查的那一項。設定裡有兩個項目時它們的 command 不同、指紋
            # 就不同，接到別人那筆會讓 seen_fp != fp 與 seen_hash == now_hash 同時
            # 成立——回報「內容在核可之後被改寫過」，一個擋住流程又查不出所以然的
            # 假警報（2026-09-14 兩邊審查都指到這裡）。多於一個時退回「首次執行」：
            # 少一次偵測機會是已知代價，誤擋是新傷害。
            legacy = all_seen.get(cur_path)
            if isinstance(legacy, dict) and legacy.get("fingerprint"):
                rec = legacy
                adopted = True
        seen_fp = str(rec.get("fingerprint", ""))
        seen_hash = str(rec.get("trusted_hash", ""))

        out, degraded = [], []
        if seen_fp and seen_fp != fp and seen_hash and seen_hash == now_hash:
            # 內容變了、codex 那邊的雜湊卻沒換 → 沒有重新核可過。
            out.append("閘門的內容被改寫過（或剛裝上），而 codex 的 "
                       "trusted_hash 未更新——代表尚未重新核可，hook 不會執行"
                       "（回 codex 用 /hooks 重新核可。/hooks 已經顯示 Active 卻還出現這則訊息時，"
                       "由使用者跑 install_codex_path_gate.py --confirm-trust）")
            # 不更新基準，否則下次就看不出來了
            return [], out, []

        # **兩者互斥，要用 elif。** 檔案毀損時 seen_fp 也是空的，兩個獨立的 if 會同時
        # 成立，於是同一次執行既說「首次記錄基準」又說「讀取失敗，基準已重建」
        # ——自相矛盾的提示會讓人不知道該信哪一句（2026-09-14 審查指出）。
        if load_failed:
            out.append("[GATE] ⚠️  %s 讀取失敗，基準已重建——無法判斷本次是否被改寫"
                       % SEEN_FILE)
            degraded.append("%s 讀取失敗（毀損、格式不對或無權限），基準已重建" % SEEN_FILE)
        elif not seen_fp:
            # **首次執行沒有基準可比。** 早期版本在這裡靜悄悄回空，
            # 於是「已經被改寫」與「第一次跑」長得一模一樣（審查指出）。講出來。
            out.append("[GATE] 首次記錄閘門內容基準"
                       "——本次無法判斷它是否在核可之後被改寫過")
            degraded.append("首次執行，沒有基準可比（下次起就有）")

        try:
            all_seen[slot] = {"fingerprint": fp, "trusted_hash": now_hash,
                              # 路徑自帶，清理時就不必從鍵反推（見 _slot_path）
                              "hooks_path": cur_path}
            # **順手掃掉已經不存在的那些。** 沒有這一步，每個出現過的 hooks.json 路徑
            # 都會永遠留一筆——實測本機累積到 127 筆、126 筆指向早就刪掉的暫存目錄
            # （2026-09-14）。判準只有「檔案還在不在」，還在的一律保留：
            # 「這份設定上次看到的內容指紋」正是它存在的理由。
            # 只在寫入時做，不在讀取時做——讀取路徑要能在唯讀環境下運作。
            # 清理分兩種，條件不一樣：
            #   (a) 指向的 hooks.json 已經不存在 → 任何一筆都可以清，那是死資料。
            #   (b) 舊鍵格式 → **只清屬於這一份 hooks.json 的**。
            # (b) 這個限制是重點：接手是局部的（只接當前這份），刪除若是全域的，
            # 別份設定的舊鍵會在它自己還沒跑過之前就被我們刪掉——接不到卻刪得掉，
            # 那個縫比它要修的問題更糟（2026-09-14 審查列為 High）。
            # 本輪若沒接手（sole 為假），連自己這份的舊鍵也不能刪，否則同樣是丟資料。
            for dead in list(all_seen):
                if dead == slot:
                    continue
                rec_d = all_seen[dead]
                dead_path = _slot_path(dead, rec_d)
                if (isinstance(rec_d, dict) and rec_d.get("fingerprint") == "unapproved"):
                    continue        # 可能是另一份設定正要發布，檔案還沒出現
                if not os.path.exists(dead_path):
                    del all_seen[dead]
                elif (adopted and _is_legacy_record(rec_d)
                        and dead_path == cur_path):
                    # 只有**真的接手過**才刪。用 sole 當條件的話，
                    # 「單一項目但接手失敗（舊紀錄殘缺）」仍會刪——那就是丟資料。
                    del all_seen[dead]
            _save_seen(all_seen, seen_dir)
        except OSError as exc:
            out.append("[GATE] ⚠️  寫不進 %s——下次仍然沒有基準可比" % SEEN_FILE)
            degraded.append("寫不進 %s（%s）——偵測不會自行恢復" % (SEEN_FILE, exc))
        return out, [], degraded
    finally:
        lock.__exit__(None, None, None)

def _trust_report(hooks_path: str, found: list) -> tuple:
    """回報本閘門在 codex 眼中的信任狀態。回傳 (訊息, 問題, 偵測降級原因)。

    **問題要回傳出去，不能只印。** 早期版本只 print，probe 照樣 exit 0，
    於是「本次 hook 不會執行」被自動化當成成功——這正是本檔一路在修的那個形狀
    （2026-09-14 審查判為 ERROR）。

    驗得到：信任項目在不在、有沒有 trusted_hash、有沒有被 enabled = false 停用。
    驗不到：trusted_hash 是否仍**相符**——雜湊輸入無法重現（試過 command、
    hook 物件的多種序列化、整個 entry，皆不命中）。所以綠燈只是必要條件。
    """
    msgs, problems, degraded = [], [], []
    # **trust 只在沒有 bypass 旗標時才是必要條件。**
    # 拋棄式 CODEX_HOME（e2e 與單元測試的隔離環境）建立不了 trust，
    # 那些呼叫端因此會傳旗標；對它們要求 trust 是誤報（2026-09-14 實測踩到）。
    # 由呼叫端宣告：codex_exec_core.sh 不傳旗標，所以它設 CODEX_GATE_REQUIRE_TRUST=1。
    # **預設就是要求。** 早期版本是 opt-in（沒設＝不要求），那是 fail-open：
    # 拼錯、忘了更新呼叫端、新寫的腳本沒設，trust 問題就自動不算問題
    # （2026-09-14 審查指出）。要豁免的人明講 =0——只有會傳 bypass 旗標的
    # 拋棄式環境才有資格豁免，而那是少數。
    required = os.environ.get("CODEX_GATE_REQUIRE_TRUST", "1") != "0"

    def _report(text):
        """必要時擋下，否則只是說明現況——訊息照印，不改變結論。"""
        if required:
            problems.append(text)
        else:
            msgs.append("[GATE] 信任狀態（未要求）：%s" % text)

    cfg = os.path.join(os.path.dirname(hooks_path), "config.toml")
    if not os.path.isfile(cfg):
        _report("找不到 %s，無法確認 hook 是否受信任" % cfg)
        return msgs, problems, degraded

    # **先算指紋、再讀核可狀態，順序不能反。** 安裝器在新內容出現之前就記好「待核可」，
    # 所以指紋是新內容時，之後讀到的雜湊一定對得上那筆紀錄；反過來就可能把
    # 新內容配上更舊的雜湊存成基準。
    fps = {(i, j): _entry_fingerprint(hooks_path, i, j) for i, j in found}
    state = _trust_state(cfg)
    if state is None:
        _report("讀不到或解析不了 %s 的 [hooks.state]" % cfg)
        return msgs, problems, degraded

    for i, j in found:
        key = "%s:pre_tool_use:%d:%d" % (hooks_path, i, j)
        entry = _trust_entry(state, hooks_path, i, j)
        # **型別要驗。** 早期版本只看 truthy，於是數字、陣列、任意字串都算「有信任」，
        # 而 entry 不是 dict 時還會 AttributeError（2026-09-14 審查指出）。
        # 信任判斷不該接受「看起來有東西」。
        if entry is None:
            # **這一支是全新機器的預設狀態**，不是邊角案例。2026-09-14 加型別檢查時
            # 把這個判斷句整個換掉，於是它變成 `continue` 後面的死碼，entry 為 None
            # 就掉到下面 `entry.get(...)` 拋 AttributeError——probe 以 exit 1 收場，
            # 對外宣告的「未就緒＝3」當場失效，使用者看到 traceback 而不是「去 /hooks 核可」。
            _report("本閘門尚未在 codex 中受信任——不會執行。"
                    "請在 codex 裡核可它（/hooks 看 Installed／Active）。鍵：%s" % key)
        elif not isinstance(entry, dict):
            _report("信任項目的格式不對（不是表）——無法確認 codex 會執行它。鍵：%s" % key)
        elif entry.get("enabled") is False:
            _report("本閘門在 codex 中被停用（enabled = false）——不會執行")
        elif not (isinstance(entry.get("trusted_hash"), str)
                  and entry["trusted_hash"].strip()):
            _report("信任項目的 trusted_hash 缺失或格式不對（應為非空字串）"
                    "——無法確認 codex 會執行它")
        else:
            msgs.append("[GATE] 信任狀態：已登錄、有 trusted_hash、未停用"
                        "（**無法驗證雜湊是否仍相符**——改過內容就要重新核可）")
            # 三個管道分開接。早期版本靠「訊息開頭是不是 [GATE]」來分辨說明與失敗，
            # 那讓分類取決於字串長相——改一行文案就會把「第一次執行」誤判成
            # 「閘門被動過」而擋下正常流程（2026-09-14 改為由回傳結構承擔）。
            fp_msgs, fp_problems, fp_degraded = _fingerprint_check(
                hooks_path, entry, i, j, sole=len(found) == 1, fp=fps[(i, j)])
            msgs.extend(fp_msgs)
            for _t in fp_problems:
                _report(_t)
            degraded.extend(fp_degraded)
    return msgs, problems, degraded


def probe(path: str, data: dict, pre: list, found: list) -> int:
    """驗證閘門「真的會擋」，而不只是「檔案在」。

    早期版本只檢查註冊的 command 字串裡有沒有 `codex_path_gate.py`——
    用 `command = "echo /tmp/codex_path_gate.py"` 就能騙過它，probe 照樣回綠燈
    （2026-09-10 審查實測）。所以現在：
      1. 比對 **exact command**、matcher 與 type，與本腳本會安裝的內容逐欄一致；
      2. **執行實際註冊的那條 command**（不是我們自己重組一條），
         餵越界 payload，要求 exit 0 且回出正確格式的 deny。
    第 2 點是關鍵：閘門被改壞、直譯器失效、輸出 envelope 寫錯（那會讓 codex fail-open）
    都只有實跑才驗得出來。

    仍然要記得：**probe 綠燈 ≠ 這次實跑受保護**。codex 的 hook 是 fail-open 的，
    而 probe 與實際執行是兩個不同的時間點。agy 那邊踩過同一個坑。
    """
    problems = []
    if not os.path.isfile(path):
        problems.append("hooks.json 不存在：%s" % path)
    if not found:
        problems.append("PreToolUse 沒有註冊本閘門（owner=%s）" % OWNER)

    gp = gate_path()
    if not os.path.isfile(gp):
        problems.append("閘門腳本缺失：%s" % gp)

    try:
        expected = hook_entry()
    except SystemExit as exc:
        # 保留全部行數：那幾行正是「該怎麼修」的指引，只取第 0 行等於把排查步驟丟掉
        # （2026-09-13 agy 指出）。
        problems.append(str(exc))
        expected = None

    registered_cmd = None
    registered_timeout = 5.0
    for i, j in found:
        item = pre[i]
        hook = item["hooks"][j]
        if item.get("matcher") != MATCHER:
            problems.append("matcher 不是 %r，實得 %r——涵蓋不到所有工具"
                            % (MATCHER, item.get("matcher")))
        if expected is not None:
            # commandWindows 之類的平台專屬欄位也要看：不論 codex 實際偏好哪一個，
            # 「註冊內容與本腳本會產生的逐欄一致」這條契約就該涵蓋它——
            # 只比對 command 的話，commandWindows 被改成 no-op 時 probe 仍是綠的
            # （2026-09-13 codex 指出）。
            extra = set(hook) - set(expected) - {"owner", "statusMessage"}
            if extra:
                problems.append("hook 有預期外的欄位：%s（可能被竄改，或 codex 會優先採用它）"
                                % ", ".join(sorted(extra)))
            for key in ("command", "type"):
                if hook.get(key) != expected.get(key):
                    problems.append("hook 的 %s 與預期不符：\n    預期 %r\n    實得 %r"
                                    % (key, expected.get(key), hook.get(key)))
        registered_cmd = hook.get("command")
        # timeout 也要逐欄比對：codex 依這個值殺 hook，probe 卻自己決定等多久的話，
        # 「註冊值被改小到會逾時」這種竄改永遠不會被 probe 看見（codex 審查指出）。
        if expected is not None and hook.get("timeout") != expected.get("timeout"):
            problems.append("hook 的 timeout 與預期不符：預期 %r，實得 %r"
                            % (expected.get("timeout"), hook.get("timeout")))
        if isinstance(hook.get("timeout"), (int, float)) and hook["timeout"] > 0:
            registered_timeout = float(hook["timeout"])

    # 實跑**註冊的那條 command**，而且要**照 codex 的方式啟動**：naive 空白切分、不經 shell。
    # 這一點是這道閘門曾經整整失效而沒被發現的唯一原因——早期版本用 shell=True，
    # 而 shell 看得懂引號、codex 看不懂，於是 probe 永遠綠燈、真實執行永遠 fail-open
    # （2026-09-13 端到端實測）。probe 的價值完全取決於它跑得像不像真的那一端。
    if registered_cmd and not problems:
        cwd = os.path.dirname(os.path.abspath(__file__))
        payload = json.dumps({"hook_event_name": "PreToolUse", "tool_name": "view_image",
                              "cwd": cwd, "tool_input": {"path": os.path.abspath(os.sep)}})
        try:
            # **兩端的編碼都要釘死。** 閘門的 deny 理由帶中文：cp950 編得動中文，
            # 所以平常不出事；但呼叫端只要有 PYTHONIOENCODING=utf-8，子行程就改吐
            # UTF-8，而 text=True 這端仍用系統碼頁解——reader thread 死掉、
            # stdout 變 None，probe 會把編碼不合報成「閘門沒有輸出」
            # （2026-09-13 由 test_codex_path_gate.py 抓到）。
            # **不要注入 PYTHONIOENCODING。** 早期版本為了自己好解碼而設了它，
            # 結果是再一次「人為修好子行程的環境」——codex 呼叫時沒有那個變數，
            # 於是 probe 綠燈而真實執行可能不同（2026-09-13 兩位審查者都指出，
            # 與當初 shell=True 看得懂引號是同一個錯誤的第二次發作）。
            # 閘門現在只輸出純 ASCII JSON，父端用任何 codec 解都一樣。
            # timeout 用**註冊的那個值**：註冊 5 秒卻等 10 秒的話，
            # 一個會逾時的 hook 在 probe 這裡照樣是綠的。
            # **split() 與 codex 的 parser 不保證等價**（引號、環境變數展開都可能不同）。
            # 拿不到 codex 的 parser，所以改成把歧義本身擋掉：本安裝器產生的 command
            # 不含引號、不含空白、不含 shell metacharacter，在這個前提下任何合理的
            # 切法都得到同樣結果。前提不成立就講明白，不要假裝這裡驗過了
            # （2026-09-14 sol 審查指出 probe 只是重複了同一個假設）。
            ambiguous = [c for c in ('"', "'", "`", "$", "%", "&", "|", "<", ">", ";")
                         if c in registered_cmd]
            if ambiguous:
                problems.append(
                    "註冊的 command 含有可能改變解析方式的字元（%s）——"
                    "probe 用空白切分驗證，無法確認與 codex 的解析一致"
                    % " ".join(ambiguous))
            res = subprocess.run(registered_cmd.split(), input=payload,
                                 capture_output=True, text=True, encoding="utf-8",
                                 errors="replace", timeout=registered_timeout,
                                 env=dict(os.environ, CODEX_COWORK_PATH_GATE="1",
                                          CODEX_COWORK_WORKSPACE_ROOT=cwd))
            if res.returncode != 0:
                problems.append("註冊的 command 以 exit %d 結束（codex 不會照閘門的判斷處理）"
                                % res.returncode)
            else:
                out = json.loads(res.stdout) if res.stdout.strip() else {}
                hso = out.get("hookSpecificOutput", {})
                if hso.get("permissionDecision") != "deny":
                    problems.append("閘門對越界路徑沒有回 deny，實得：%r" % res.stdout[:200])
                elif hso.get("hookEventName") != "PreToolUse":
                    problems.append("deny 的 hookEventName 不對：%r" % hso.get("hookEventName"))
        except Exception as exc:  # noqa: BLE001
            problems.append("實跑註冊的 command 失敗：%s" % exc)

    # **信任檢查要在判讀之前。** 未受信任的 hook 不會執行，那就是「未就緒」——
    # 放到判讀之後的話，訊息印了但 exit code 仍是 0，自動化看到的是成功
    # （2026-09-14 審查判為 ERROR；而我第一次修它時正是把它放在判讀之後）。
    trust_msgs, trust_problems, trust_degraded = _trust_report(path, found)
    for line in trust_msgs:
        print(line)
    problems.extend(trust_problems)

    if problems:
        print("codex 路徑閘門未就緒：", file=sys.stderr)
        for p_ in problems:
            print("  - %s" % p_, file=sys.stderr)
        print("  安裝：%s %s" % (sys.executable, os.path.abspath(__file__)), file=sys.stderr)
        return 3

    print("[GATE] 路徑閘門就緒（已比對 exact command 並實跑驗證回 deny）")

    # 這份設定裡的其他 hook 各自需要自己的 trust；列出來是為了讓使用者看得見有誰在，
    # 不只本閘門也不只 PreToolUse。這裡把清單印出來讓它可見。
    # 刻意**不做**基線比對：那套機制自己有繞過路徑（冒用 owner 掛在其他事件即可
    # 逃過檢查），且能改 hooks.json 的同使用者程序通常也能改基線檔——
    # 它防不了它宣稱要防的東西，卻讓攻擊面淨增加（2026-09-10 兩位審查者一致判定）。
    others = []
    hooks_root = data.get("hooks", {}) if isinstance(data, dict) else {}
    for event, entries in sorted(hooks_root.items()):
        if not isinstance(entries, list):
            continue
        for item in entries:
            if not isinstance(item, dict):
                continue
            for hook in item.get("hooks", []):
                if isinstance(hook, dict) and not is_ours(hook):
                    others.append("%s / %s → %s" % (event, item.get("matcher", "-"),
                                                    (hook.get("command") or "")[:70]))
    if others:
        print("[GATE] 這份設定裡的其他 hook（各自需要自己的 trust 才會執行）：")
        for o in others:
            print("[GATE]   %s" % o)

    # 隔離的 cowork 設定**就是**正常路徑，對它示警等於每次都響一次
    # ——雜訊化的警告等於沒有警告（2026-09-14 自檢）。
    # ---------- 信任狀態（2026-09-14 新增）----------
    # hook 要有 codex 的 persisted trust 才會執行。使用者在 codex 裡核可後，
    # 狀態寫在 config.toml 的 [hooks.state.'<hooks.json 路徑>:<event>:<i>:<j>']。
    # **內容一改 trust 就失效**，而失效是靜默的——閘門還在設定裡，只是不會被執行。
    home = os.environ.get("CODEX_HOME")
    known_real = {os.path.realpath(os.path.join(os.path.expanduser("~"), ".codex"))}
    # 舊版曾用 ~/.codex-cowork 當隔離設定（2026-09-14 移除），裡面有 auth.json 的 hardlink。
    # 那個目錄現在放 lockdown 探針的紀錄，所以憑證還在才提醒。
    obsolete = os.path.join(os.path.expanduser("~"), ".codex-cowork", "auth.json")
    if os.path.lexists(obsolete):
        print("[GATE] ⚠️  偵測到已淘汰的憑證 hardlink %s（不再被使用）" % obsolete)
        print("[GATE]     確認無誤後可刪除這個檔；同目錄的 lockdown-probe-pass 是探針紀錄，要留")
    if home and os.path.realpath(home) not in known_real:
        print("[GATE] ⚠️  CODEX_HOME 不是預設位置（%s）——上面那份清單來自它，請確認來源可信"
              % home)

    # **「驗不了」要跟「驗過了」長得不一樣。** 閘門本身就緒（上面每一項都實跑驗過），
    # 但改寫偵測失效時，這次少掉的是「它有沒有在核可之後被動過手腳」這個判斷。
    # 不算未就緒——那會擋掉每台新機器的第一次執行，而被擋的人只會去設
    # CODEX_GATE_REQUIRE_TRUST=0，比現狀更糟。但也不該混進 exit 0：自動化只看離開碼
    # （2026-09-14 審查列為 WARNING）。放在最尾端，才不會吃掉上面那些與降級無關的訊息。
    if trust_degraded:
        print("[GATE] ⚠️  閘門就緒，但改寫偵測降級——無法判斷它是否在核可之後被改過：")
        for d_ in trust_degraded:
            print("[GATE]     - %s" % d_)
        return 5
    return 0


def main() -> int:
    # cp950 主控台印 emoji 會拋 UnicodeEncodeError。這裡不是裝飾問題：
    # 非預設 CODEX_HOME 時 probe 必定走到那行警告，整支就 exit 1，
    # 被呼叫端當成「閘門未就緒」——一道健康檢查因為一個字元而全滅
    # （2026-09-13 由 test_codex_exec.sh 的 noconv 案例抓到）。
    # 修法是把輸出編碼固定成 UTF-8，不是把 emoji 拿掉了事。
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8")
        except (AttributeError, OSError, ValueError):
            pass          # 不支援 reconfigure 的環境維持原樣，不因此中斷

    ap = argparse.ArgumentParser(description=__doc__)
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--uninstall", action="store_true", help="移除本閘門（其餘 hook 一律不動）")
    mode.add_argument("--check", action="store_true", help="只回報狀態，不修改任何檔案")
    mode.add_argument("--confirm-trust", action="store_true",
                    help="使用者已在 codex 的 /hooks 看到本閘門是 Active，但 --probe 仍說未核可時用；agent 不得代跑")
    mode.add_argument("--probe", action="store_true",
                    help="health probe：驗證閘門確實會 deny，並列出所有將被信任執行的 hook。"
                         "就緒回 exit 0，未就緒回 exit 3（訊息走 stderr）")
    args = ap.parse_args()

    path = hooks_file()
    # **讀不到 hooks.json 時，--probe 要守住自己宣告的契約（未就緒＝3）。**
    # 早期版本讓 load() 的 OSError 直接往上拋，於是全新環境拿到 traceback 與 exit 1，
    # 測試把「還沒安裝」報成失敗，核心又把它轉成別的意思（2026-09-14 審查指出）。
    if args.probe and not os.path.isfile(path):
        print("codex 路徑閘門未就緒：", file=sys.stderr)
        print("  - 找不到 %s（尚未安裝）" % path, file=sys.stderr)
        print("  安裝：%s %s" % (sys.executable, os.path.abspath(__file__)), file=sys.stderr)
        return 3
    # 連結不支援：換掉它會弄丟使用者的連結；跟著它走，兩個 CODEX_HOME 共用同一份時核可會對錯人
    # （2026-12-24 審查指出）。--check 只看不判斷，照樣能用。
    if os.path.islink(path) and not args.check:
        print("ERROR: %s 是連結（指向 %s），沒有修改任何東西。\n"
              "請先把它換成一般檔案（把目標檔複製過來）再跑一次。" % (path, os.path.realpath(path)),
              file=sys.stderr)
        return 3 if args.probe else 1
    # **唯讀操作不必搶鎖**：--check／--probe 只讀不寫，讓它們在安裝進行中仍能回報狀態。
    lock = None
    if not (args.check or args.probe):
        lock = _HooksLock(path)
        lock.__enter__()
    try:
        return _run(args, path, lock)
    finally:
        if lock is not None:
            lock.__exit__(None, None, None)


def _run(args, path: str, lock) -> int:
    """實際流程；拆出來是為了讓鎖的釋放涵蓋所有 return 路徑。"""
    try:
        data = load(path)
    except json.JSONDecodeError as exc:
        print("ERROR: %s 不是合法 JSON：%s" % (path, exc), file=sys.stderr)
        return 1

    # 合法 JSON 但結構不對時要明確拒絕，不要讓 setdefault 拋 AttributeError。
    if not isinstance(data, dict):
        print("ERROR: %s 的頂層不是物件，拒絕修改" % path, file=sys.stderr)
        return 1
    hooks = data.setdefault("hooks", {})
    if not isinstance(hooks, dict):
        print("ERROR: hooks 不是物件，拒絕修改", file=sys.stderr)
        return 1
    pre = hooks.setdefault("PreToolUse", [])
    if not isinstance(pre, list):
        print("ERROR: hooks.PreToolUse 不是陣列，拒絕修改", file=sys.stderr)
        return 1

    found = _find_ours(pre)

    if args.probe:
        return probe(path, data, pre, found)

    if args.confirm_trust:
        return _confirm_trust(path, found)

    if args.check:
        print("hooks.json：%s" % path)
        print("閘門狀態：%s" % ("已安裝（%d 項）" % len(found) if found else "未安裝"))
        gp = gate_path()
        print("閘門腳本：%s（%s）" % (gp, "存在" if os.path.isfile(gp) else "**缺失**"))
        # **「有註冊」不等於「裝得起來」。** 只看 hooks.json 有沒有 owner 的話，
        # 路徑含空白、8.3 取不到、直譯器失效這些情況全都會回報「已安裝」，
        # 而那條設定其實根本無法執行（2026-09-13 agy 指出）。
        try:
            entry = hook_entry()
            if found and entry.get("command") != _registered_command(pre, found):
                print("**注意**：已註冊的 command 與目前環境會產生的不一致，請重跑安裝：")
                print("  已註冊：%s" % _registered_command(pre, found))
                print("  現在會產生：%s" % entry.get("command"))
        except SystemExit as exc:
            print("**環境不合格，即使已註冊也無法執行**：")
            for line in str(exc).splitlines():
                print("  %s" % line)
        others = []
        for item in pre:
            if not isinstance(item, dict):
                continue
            hooks_list = item.get("hooks")
            if not isinstance(hooks_list, list):
                # hooks 不是陣列（例如 null）時，健康檢查不該只剩 traceback
                # ——那會讓「設定壞掉」看起來像「工具壞掉」（2026-09-13 codex 指出）。
                others.append("%s/**hooks 不是陣列，設定已損壞**" % item.get("matcher"))
                continue
            for hook in hooks_list:
                if not is_ours(hook):
                    others.append("%s/%s" % (item.get("matcher"), hook.get("owner") if isinstance(hook, dict) else "?"))
        print("其他 PreToolUse hook（matcher/owner）：%s" % (others or "無"))
        print("\n提醒：hook 需要 codex 的 persisted trust 才會執行（在 codex 裡逐一核可）。")
        print("      2026-09-14 起核心**不再傳** --dangerously-bypass-hook-trust，")
        print("      所以上面每一個 hook 都各自要你核可過才會跑——值得偶爾看一眼。")
        return 0

    if args.uninstall:
        if not found:
            print("閘門未安裝，無須移除。")
            return 0
        backup = _backup(path)
        others_before = _neighbours(pre)
        # 只拿掉自己的 hook 物件；同 entry 的其他 hook 原樣保留。
        touched = sorted({i for i, _ in found}, reverse=True)
        for i, j in reversed(found):
            pre[i]["hooks"].pop(j)
        # 只清理「**本次動過**、且 matcher 正是我們用的那個」而變空的 entry。
        # 早期版本無差別清掉所有空 entry——使用者原本就有的
        # `{"matcher":"^Other$","hooks":[]}` 會被一起刪掉，
        # 那違反「鄰居 hook 一律不動」的承諾（2026-09-10 兩位審查者都指出）。
        for i in touched:
            item = pre[i]
            if (isinstance(item, dict) and item.get("matcher") == MATCHER
                    and isinstance(item.get("hooks"), list) and not item["hooks"]):
                pre.pop(i)
        if not pre:
            hooks.pop("PreToolUse", None)
        _warn_moved(others_before, _neighbours(pre))     # 先印再寫：寫完才中斷的話，重跑看不到
        _write_atomic(path, data)
        print("已移除閘門（%d 項）。備份：%s" % (len(found), backup))
        return 0

    gp = gate_path()
    if not os.path.isfile(gp):
        print("ERROR: 找不到閘門腳本：%s" % gp, file=sys.stderr)
        return 1

    record_interpreter()
    hook_obj = hook_entry()
    others_before = _neighbours(pre)
    if len(found) == 1 and pre[found[0][0]].get("matcher") == MATCHER:
        # **一般升級走這裡：原地換掉，不動任何位置。** codex 用 (entry, hook) 的位置認核可，
        # 先刪再加會讓排在後面的 hook 往前移，核可對不上而被靜默略過
        # （2026-12-24 審查指出，本機的 hooks.json 就是這種排列）。
        i, j = found[0]
        if pre[i]["hooks"][j] == hook_obj:
            print("閘門已是最新，沒有修改 %s" % path)
            return 0
        pre[i]["hooks"][j] = hook_obj
        action = "已更新"
    elif found:
        # **先把屬於我們的 hook 從所有 entry 移除，再統一放進 `.*` 的 entry。**
        # 早期版本在原地 pop 一個、又照 `found` 的原索引去 pop 其餘重複項，
        # 同一 entry 內有重複時會刪到鄰居 hook 或直接 IndexError；
        # 「原 entry 空了就清掉」那段還寫在 matcher 不等於 .* 的分支裡卻要求等於，
        # 永遠不會執行（2026-09-13 agy 指出）。不做索引手術就沒有這兩個問題。
        #
        # matcher 不對時**搬家**而不是改寫那個 entry：直接把 entry 的 matcher 改成 `.*`
        # 會把同 entry 的第三方 hook 一起擴大到匹配所有工具，而且是在
        # `--dangerously-bypass-hook-trust` 之下（2026-09-13 codex 指出）。
        relocated_from = None
        for idx in range(len(pre) - 1, -1, -1):
            item = pre[idx]
            if not isinstance(item, dict) or not isinstance(item.get("hooks"), list):
                continue
            kept = [h for h in item["hooks"] if not is_ours(h)]
            if len(kept) == len(item["hooks"]):
                continue
            if item.get("matcher") != MATCHER and relocated_from is None:
                relocated_from = item.get("matcher")
            item["hooks"] = kept
            # 只清掉「我們自己建的、且已空」的 entry；別人的空 entry 一律不動。
            if not kept and item.get("matcher") == MATCHER:
                pre.pop(idx)

        target = next((it for it in pre
                       if isinstance(it, dict) and it.get("matcher") == MATCHER
                       and isinstance(it.get("hooks"), list)), None)
        if target is None:
            target = {"matcher": MATCHER, "hooks": []}
            pre.append(target)
        target["hooks"].append(hook_obj)
        if relocated_from is not None:
            print("[GATE] 既有設定的 matcher 是 %r，已把本閘門搬到 %r 的 entry"
                  % (relocated_from, MATCHER))
        action = "已更新"
    else:
        # 優先掛進既有的 `.*` entry，沒有才新建一個。
        target = None
        for item in pre:
            if isinstance(item, dict) and item.get("matcher") == MATCHER \
                    and isinstance(item.get("hooks"), list):
                target = item
                break
        if target is None:
            pre.append({"matcher": MATCHER, "hooks": [hook_obj]})
        else:
            target["hooks"].append(hook_obj)
        action = "已安裝"

    if not _note_unapproved(path, pre):
        return 1
    _warn_moved(others_before, _neighbours(pre))     # 先印再寫：寫完才中斷的話，重跑看不到
    backup = _backup(path)
    _write_atomic(path, data)

    print("%s codex 路徑範圍閘門。" % action)
    print("  hooks.json：%s" % path)
    if backup:
        print("  備份：%s" % backup)
    print("  閘門：%s" % gp)
    print("\n它只在 CODEX_COWORK_PATH_GATE=1 時作用（由 wrapper 設定），")
    print("並需要在 codex 裡核可它——未受信任的 hook 不會執行，且失效是靜默的。")
    print("接著開一個新的 codex，用 /hooks 核可「檢查路徑範圍…」，再驗證：")
    print("  %s %s --probe" % (interpreter(), os.path.abspath(__file__)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
