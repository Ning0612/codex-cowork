#!/usr/bin/env python3
"""codex 路徑範圍檢查的單元測試。

跑法：<直譯器> codex-cowork/tests/test_codex_path_gate.py
直譯器用 ~/.claude/.python-interpreter 記的那一支（與閘門實際執行時同一支）。

端到端測試（證明真實 codex 會被擋）另見 test_codex_path_gate_e2e.sh。

**測試涵蓋的是白名單範圍內的行為。** 閘門只檢查 GUARDED 裡登錄的
(工具, 欄位)，其餘一律放行——那是刻意的、寫得出來的 fail-open，
不是漏掉。相關取捨見 codex_path_gate.py 檔頭。
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile

SCRIPTS = os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "scripts")
sys.path.insert(0, SCRIPTS)
import codex_path_gate as gate  # noqa: E402

# 本檔的 ✅／❌ 在 cp950 主控台會拋 UnicodeEncodeError，而那發生在第一條斷言，
# 整支測試從頭就跑不完（2026-09-13 修）。
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8")
    except (AttributeError, OSError, ValueError):
        pass

PASS = 0
FAIL = 0
SKIPPED = []
FAILED = []


def check(name, cond, detail=""):
    global PASS, FAIL
    if cond:
        PASS += 1
        print("  ✅ %s" % name)
    else:
        FAIL += 1
        FAILED.append(name)
        print("  ❌ %s\n     %s" % (name, detail))


def skip(name, why):
    """環境不允許時明確跳過。**不要算成通過**——那會讓沒跑過的東西看起來驗過了。"""
    SKIPPED.append("%s（%s）" % (name, why))
    print("  \u26a0\ufe0f  SKIP %s —— %s" % (name, why))


_UNSET = object()


def on(fn, root=_UNSET):
    """閘門只在 CODEX_COWORK_PATH_GATE=1 時作用。

    **也要清掉 CODEX_COWORK_WORKSPACE_ROOT。** 這些案例是用 payload 的 cwd 當 root 的，
    而呼叫端若正好是 cowork 啟動的 session，環境裡就帶著另一個 root，
    斷言會對著錯的 workspace 判斷——實測在 codex 環境下直接假失敗 45/1
    （2026-09-13 codex 指出）。測試不該依賴呼叫端的環境乾不乾淨。
    """
    old = os.environ.get("CODEX_COWORK_PATH_GATE")
    old_root = os.environ.pop("CODEX_COWORK_WORKSPACE_ROOT", None)
    if root is not _UNSET:
        os.environ["CODEX_COWORK_WORKSPACE_ROOT"] = root
    os.environ["CODEX_COWORK_PATH_GATE"] = "1"
    try:
        return fn()
    finally:
        if old is None:
            os.environ.pop("CODEX_COWORK_PATH_GATE", None)
        else:
            os.environ["CODEX_COWORK_PATH_GATE"] = old
        if old_root is not None:
            os.environ["CODEX_COWORK_WORKSPACE_ROOT"] = old_root


def gate_tests(ws, outside, inside_file, outside_file):
    print("\n[1. 作用範圍]")
    old = os.environ.pop("CODEX_COWORK_PATH_GATE", None)
    r = gate.decide({"tool_name": "view_image", "cwd": ws,
                     "tool_input": {"path": outside_file}})
    check("未設環境變數時完全不干預", r is None, repr(r))
    if old is not None:
        os.environ["CODEX_COWORK_PATH_GATE"] = old

    print("\n[2. 白名單之外一律放行（誠實的 fail-open）]")
    for tool, ti, label in [
        ("Bash", {"command": "cat %s" % outside_file}, "Bash 交給 safety_guard"),
        ("write_file", {"path": outside_file, "content": "x"}, "未登錄的寫入工具"),
        ("edit_file", {"path": "a.py", "old_str": "/api/v1/query"}, "未登錄的編輯工具"),
        ("unknown_tool", {"q": outside_file}, "未知工具"),
    ]:
        r = on(lambda t=tool, i=ti: gate.decide({"tool_name": t, "cwd": ws, "tool_input": i}))
        check("%s 不被檢查" % label, r is None, repr(r))

    r = on(lambda: gate.decide({"tool_name": "view_image", "cwd": ws,
                                "tool_input": {"caption": outside_file}}))
    check("已登錄工具的未登錄欄位不被檢查", r is None, repr(r))

    print("\n[3. 登錄範圍內的路徑判定]")
    cases = [
        ({"path": inside_file}, False, "workspace 內的絕對路徑"),
        ({"path": "a.png"}, False, "workspace 內的相對路徑"),
        ({"path": "sub/inner.png"}, False, "workspace 內的多層相對路徑"),
        ({"path": outside_file}, True, "workspace 外的絕對路徑"),
        ({"path": os.path.join("..", os.path.basename(outside), "secret.png")}, True,
         "../ 穿越"),
        ({"path": "./sub/../../%s/secret.png" % os.path.basename(outside)}, True,
         "混雜 ./ 與 ../ 的穿越"),
        ({"path": os.path.join(outside, "no_such_dir", "ghost.png")}, True,
         "外部的不存在路徑（寫入型目標）"),
        ({"path": "~"}, True, "~ 展開後在外"),
    ]
    for ti, want_deny, label in cases:
        r = on(lambda i=ti: gate.decide({"tool_name": "view_image", "cwd": ws,
                                         "tool_input": i}))
        check("%s → %s" % (label, "擋" if want_deny else "放行"),
              (r is not None) == want_deny, repr(r))

    print("\n[4. URI 與特殊形式]")
    uri_cases = [
        ("file://" + outside_file, "file:// 本機路徑"),
        ("file://" + outside_file + "?v=1", "file:// 帶 query"),
        ("file://" + outside_file.replace("secret", "sec%72et"), "percent-encoded"),
        ("file://127.0.0.1/etc/passwd", "file:// 帶非 localhost host"),
        ("file://" + outside_file + "%00x", "percent-encoded NUL"),
        (outside_file + "\x00", "原始 NUL"),
        ("/proc/self/fd/3", "process-relative fd"),
        ("/dev/fd/3", "/dev/fd"),
    ]
    for value, label in uri_cases:
        r = on(lambda v=value: gate.decide({"tool_name": "view_image", "cwd": ws,
                                            "tool_input": {"path": v}}))
        check("%s 被擋" % label, r is not None, repr(r))

    print("\n[5. symlink 不能繞過]")
    link = os.path.join(ws, "link_out.png")
    linked = True
    if not os.path.lexists(link):
        try:
            os.symlink(outside_file, link)
        except (OSError, NotImplementedError) as exc:
            # Windows 未開開發人員模式／未提權時是 WinError 1314。
            # 原本沒有這層保護，整支測試在這裡 traceback 中止，
            # 第 6 組與 installer 組因此從未執行過（2026-09-13 修）。
            linked = False
            skip("workspace 內指向外部的 symlink 被擋",
                 "建立 symlink 失敗：%s" % exc.__class__.__name__)
    if linked:
        r = on(lambda: gate.decide({"tool_name": "view_image", "cwd": ws,
                                    "tool_input": {"path": link}}))
        check("workspace 內指向外部的 symlink 被擋", r is not None, repr(r))

    print("\n[6. workspace root 的來源]")
    # 核心會明確傳入權威 root；payload 的 cwd 只是 fallback。
    # root 由 on() 的參數帶進去：這一組的重點就是「環境變數的 root 優先於 payload 的 cwd」，
    # 而 on() 預設會把那個變數清掉（避免呼叫端環境污染其他組），所以要明講。
    r = on(lambda: gate.decide({"tool_name": "view_image", "cwd": "/",
                                "tool_input": {"path": outside_file}}), root=ws)
    check("環境變數的 root 優先於 payload 的 cwd", r is not None, repr(r))

    r = on(lambda: gate.decide({"tool_name": "view_image",
                                "tool_input": {"path": outside_file}}))
    check("兩者都沒有時 fail-closed", r is not None, repr(r))

    print("\n[7. deny 的格式]")
    r = on(lambda: gate.decide({"tool_name": "view_image", "cwd": ws,
                                "tool_input": {"path": outside_file}}))
    hso = (r or {}).get("hookSpecificOutput", {})
    check("用 PreToolUse 的 envelope", hso.get("hookEventName") == "PreToolUse", json.dumps(r))
    check("用 permissionDecision 欄位", hso.get("permissionDecision") == "deny", json.dumps(r))
    check("理由含被擋的路徑", outside_file in hso.get("permissionDecisionReason", ""))

    print("\n[8. main() 的 stdin/stdout 行為]")
    gate_path = os.path.join(SCRIPTS, "codex_path_gate.py")
    # **父子兩端的編碼都要釘住。** text=True 的解碼用系統碼頁，而子行程的輸出編碼
    # 會被呼叫端的 PYTHONIOENCODING 改變——兩邊各自猜的結果是：呼叫端設了 utf-8 時
    # 子行程吐 UTF-8、父行程用 cp950 解，reader thread 直接死掉而 stdout 變成 None，
    # 症狀偽裝成「閘門沒有輸出」（2026-09-13 實測踩到）。
    env = dict(os.environ, CODEX_COWORK_PATH_GATE="1", PYTHONIOENCODING="utf-8")
    out = subprocess.run([sys.executable, gate_path],
                         input=json.dumps({"tool_name": "view_image", "cwd": ws,
                                           "tool_input": {"path": outside_file}}),
                         capture_output=True, text=True, encoding="utf-8", env=env)
    check("被擋時 stdout 是合法 JSON 且 exit 0",
          out.returncode == 0 and json.loads(out.stdout).get("hookSpecificOutput"),
          "rc=%s out=%r" % (out.returncode, out.stdout))

    out = subprocess.run([sys.executable, gate_path], input="not json",
                         capture_output=True, text=True, encoding="utf-8", env=env)
    check("輸入不是 JSON 時安靜放行、exit 0",
          out.returncode == 0 and out.stdout.strip() == "",
          "rc=%s out=%r" % (out.returncode, out.stdout))


def installer_tests():
    """安裝腳本：不得動到鄰居 hook，且 probe 要抗竄改。"""
    print("\n[9. 安裝腳本]")
    installer = os.path.join(SCRIPTS, "install_codex_path_gate.py")
    tmp = os.path.realpath(tempfile.mkdtemp(prefix="path_gate_inst."))
    try:
        home = os.path.join(tmp, "codex_home")
        os.makedirs(home)
        hooks_path = os.path.join(home, "hooks.json")
        original = {"hooks": {
            "SessionStart": [{"hooks": [{"owner": "third-party", "type": "command",
                                         "command": "echo session"}]}],
            "PreToolUse": [
                {"matcher": "^Bash$", "hooks": [{"owner": "codex-config",
                                                 "type": "command", "command": "echo bash"}]},
                {"matcher": ".*", "hooks": [{"owner": "neighbour",
                                             "type": "command", "command": "echo neighbour"}]},
            ]}}
        with open(hooks_path, "w", encoding="utf-8") as fh:
            json.dump(original, fh)
        # 基準檔導到暫存目錄：不設的話，這個 fixture 會把指向暫存 hooks.json 的死資料
        # 寫進使用者真正的 ~/.claude/.gate-trust-seen（2026-09-14 發現）。
        seen_file = os.path.join(tmp, "gate-trust-seen.json")
        env = dict(os.environ, CODEX_HOME=home, CODEX_GATE_SEEN_FILE=seen_file)

        def run(*args):
            return subprocess.run([sys.executable, installer, *args],
                                  capture_output=True, text=True, encoding="utf-8",
                                  env=dict(env, PYTHONIOENCODING="utf-8"))

        def read():
            with open(hooks_path, encoding="utf-8") as fh:
                return json.load(fh)

        def owners(d):
            return [(i.get("matcher"), h.get("owner"))
                    for i in d["hooks"].get("PreToolUse", []) for h in i.get("hooks", [])]

        r = run()
        check("安裝 exit 0", r.returncode == 0, r.stderr)

        def grant_trust():
            """寫入 codex 核可後會產生的信任狀態。

            TOML 的單引號是**字面字串，不做跳脫**——多寫一層反斜線，鍵就永遠對不上
            （2026-09-14 實測踩到）。
            """
            # 索引要照實際安裝結果找，不能寫死——這個 fixture 本來就有鄰居 hook，
            # 閘門不會落在 0:0（實測是 1:1）。
            pos = None
            for ii, item in enumerate(read()["hooks"]["PreToolUse"]):
                for jj, hh in enumerate(item.get("hooks", [])):
                    if isinstance(hh, dict) and hh.get("owner") == "claude-codex-path-gate":
                        pos = (ii, jj)
            assert pos is not None, "安裝後找不到閘門"
            key = "%s:pre_tool_use:%d:%d" % (hooks_path, pos[0], pos[1])
            with open(os.path.join(home, "config.toml"), "w", encoding="utf-8") as fh:
                fh.write("[hooks.state.'%s']\n" % key)
                fh.write('trusted_hash = "sha256:test-fixture"\n')

        grant_trust()
        d = read()
        check("閘門在場", (".*", "claude-codex-path-gate") in owners(d), owners(d))
        check("同 entry 的第三方 hook 保留", (".*", "neighbour") in owners(d), owners(d))
        check("其他 matcher 的 hook 保留", ("^Bash$", "codex-config") in owners(d), owners(d))
        check("非 PreToolUse 事件未被動到",
              d["hooks"].get("SessionStart") == original["hooks"]["SessionStart"])
        check("有產生備份", any(f.startswith("hooks.json.bak.") for f in os.listdir(home)))

        before = owners(read())
        run()
        check("重複安裝不產生第二份",
              owners(read()).count((".*", "claude-codex-path-gate"))
              == before.count((".*", "claude-codex-path-gate")), owners(read()))

        # **首次執行沒有基準可比，那是 exit 5（就緒但改寫偵測降級），不是 0。**
        # 兩者分開是刻意的：閘門本身驗過了，少掉的只是「有沒有在核可後被動過手腳」
        # 的判斷。原本兩種情況都回 0，自動化分不出「驗過了」與「驗不了」。
        r = run("--probe")
        check("probe 首次執行回 5（降級）",
              r.returncode == 5 and "首次執行" in r.stdout,
              "rc=%s / %s" % (r.returncode, r.stdout))
        check("probe 列出會被 bypass 一起信任的其他 hook",
              "SessionStart" in r.stdout, r.stdout)
        r = run("--probe")
        check("probe 第二次（已有基準）回 0", r.returncode == 0, r.stdout + r.stderr)
        check("基準檔沒有留下暫存碎片",
              not [f for f in os.listdir(tmp) if f.startswith("gate-trust-seen.json.")],
              os.listdir(tmp))

        def tamper(mutate):
            d = read()
            for item in d["hooks"]["PreToolUse"]:
                for h in item.get("hooks", []):
                    if h.get("owner") == "claude-codex-path-gate":
                        mutate(item, h)
            with open(hooks_path, "w", encoding="utf-8") as fh:
                json.dump(d, fh)

        # 竄改之後不重新授信：現實中改過內容就要重新核可，測試照樣走這個前提。
        tamper(lambda item, h: h.update(command="echo /tmp/codex_path_gate.py"))
        check("probe 拒絕被換成 echo 的假 command", run("--probe").returncode == 3)
        run()
        tamper(lambda item, h: item.update(matcher="^Bash$"))
        check("probe 拒絕被改窄的 matcher", run("--probe").returncode == 3)

        run()
        d = read()
        d["hooks"]["PreToolUse"] = [i for i in d["hooks"]["PreToolUse"]
                                    if not any(h.get("owner") == "claude-codex-path-gate"
                                               for h in i.get("hooks", []))]
        with open(hooks_path, "w", encoding="utf-8") as fh:
            json.dump(d, fh)
        check("probe 在閘門被移除時回 3", run("--probe").returncode == 3)

        # 上面幾步為了測 probe 而粗暴刪過整個 entry，鄰居 hook 也跟著沒了。
        # 卸載測試要驗的正是「鄰居不受影響」，所以先把初始狀態重建乾淨。
        d = json.loads(json.dumps(original))
        d["hooks"]["PreToolUse"].append({"matcher": "^Other$", "hooks": []})
        with open(hooks_path, "w", encoding="utf-8") as fh:
            json.dump(d, fh)
        run()
        run("--uninstall")
        d = read()
        matchers = [i.get("matcher") for i in d["hooks"].get("PreToolUse", [])]
        check("卸載後本閘門消失",
              (".*", "claude-codex-path-gate") not in owners(d), owners(d))
        check("卸載保留鄰居 hook", (".*", "neighbour") in owners(d), owners(d))
        check("卸載保留鄰居原本就空的 entry", "^Other$" in matchers, matchers)
        check("重複卸載不報錯", run("--uninstall").returncode == 0)

        with open(hooks_path, "w", encoding="utf-8") as fh:
            fh.write("[1, 2, 3]")
        r = run()
        check("頂層不是物件時明確拒絕",
              r.returncode == 1 and "頂層不是物件" in r.stderr, r.stderr)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def interpreter_record_tests():
    """第一次安裝要記下直譯器；已有可用的紀錄不能動；虛擬環境的不能記。"""
    tmp = os.path.realpath(tempfile.mkdtemp(prefix="path_gate_rec."))
    try:
        mod = _load_installer()
        home = os.path.join(tmp, "home")
        record = os.path.join(home, ".claude", ".python-interpreter")

        def run(prefix=None):
            """在假的家目錄裡跑 record_interpreter，回傳 (錯誤訊息, 紀錄內容)。"""
            saved = {k: os.environ.get(k) for k in ("HOME", "USERPROFILE")}
            old_prefix = sys.prefix
            os.environ["HOME"] = os.environ["USERPROFILE"] = home
            sys.prefix = prefix or sys.base_prefix
            try:
                mod.record_interpreter()
                err = ""
            except SystemExit as exc:
                err = str(exc)
            finally:
                sys.prefix = old_prefix
                for k, v in saved.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v
            if not os.path.isfile(record):
                return err, None
            with open(record, encoding="utf-8") as fh:
                return err, fh.read().strip()

        err, got = run(prefix=os.path.join(tmp, "venv"))
        check("虛擬環境的 python 不記", "虛擬環境" in err and got is None, (err, got))
        err, got = run()
        check("第一次安裝記下目前的直譯器", not err and got == sys.executable, (err, got))
        # 用另一個名字指到同一支 python：能跑但路徑不同，才看得出有沒有被改寫
        other = os.path.join(tmp, "otherpython")
        try:
            os.symlink(sys.executable, other)
        except OSError:
            skip("已有可用的紀錄不改寫", "這台不能建 symlink")
        else:
            with open(record, "w", encoding="utf-8") as fh:
                fh.write(other + "\n")
            err, got = run()
            check("已有可用的紀錄不改寫", not err and got == other, (err, got))
        for bad in ("python3", os.path.join(tmp, "gone"), ""):
            with open(record, "w", encoding="utf-8") as fh:
                fh.write(bad + "\n")
            err, got = run()
            check("無效的紀錄（%r）會補上" % os.path.basename(bad), not err and got == sys.executable, (err, got))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def hooks_file_safety_tests():
    """hooks.json 是連結時不動它；備份的權限不能比原檔寬。"""
    installer = os.path.join(SCRIPTS, "install_codex_path_gate.py")
    tmp = os.path.realpath(tempfile.mkdtemp(prefix="path_gate_link."))
    try:
        env = dict(os.environ, CODEX_HOME=tmp, PYTHONIOENCODING="utf-8",
                   CODEX_GATE_SEEN_FILE=os.path.join(tmp, "seen.json"))
        real, link = os.path.join(tmp, "dotfiles.json"), os.path.join(tmp, "hooks.json")
        with open(real, "w", encoding="utf-8") as fh:
            fh.write("{}")
        try:
            os.symlink(real, link)
        except OSError:
            skip("hooks.json 是連結時停下來", "這台不能建 symlink")
        else:
            for args, want in (([], 1), (["--uninstall"], 1), (["--confirm-trust"], 1), (["--probe"], 3)):
                r = subprocess.run([sys.executable, installer, *args], capture_output=True,
                                   text=True, encoding="utf-8", env=env)
                with open(real, encoding="utf-8") as fh:
                    check("hooks.json 是連結時停下來（%s）" % (args or "安裝"),
                          r.returncode == want and "是連結" in r.stderr and os.path.islink(link)
                          and fh.read() == "{}", r.stderr)
            os.unlink(link)
        if os.name == "nt":
            skip("備份與改寫後都只給本人讀寫", "Windows 不看 POSIX 權限位元")
        else:
            os.chmod(real, 0o660)
            mod = _load_installer()
            backup = mod._backup(real)
            mod._write_atomic(real, {})
            check("備份與改寫後都只給本人讀寫", all(
                os.stat(p).st_mode & 0o777 == 0o600 for p in (backup, real)))
        r = subprocess.run([sys.executable, installer, "--check", "--probe"], capture_output=True,
                           text=True, encoding="utf-8", env=env)
        check("模式選項互斥", r.returncode == 2 and "not allowed" in r.stderr, r.stderr)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def upgrade_tests():
    """升級登錄內容：別的 hook 位置不能動，舊的核可也不能被當成新的。"""
    print("\n[9b. 升級既有登錄]")
    installer = os.path.join(SCRIPTS, "install_codex_path_gate.py")
    tmp = os.path.realpath(tempfile.mkdtemp(prefix="path_gate_up."))
    try:
        hooks_path = os.path.join(tmp, "hooks.json")
        seen_file = os.path.join(tmp, "seen.json")
        env = dict(os.environ, CODEX_HOME=tmp, CODEX_GATE_SEEN_FILE=seen_file,
                   PYTHONIOENCODING="utf-8")
        env.pop("CODEX_GATE_REQUIRE_TRUST", None)

        def run(*args):
            return subprocess.run([sys.executable, installer, *args],
                                  capture_output=True, text=True, encoding="utf-8", env=env)

        def read():
            with open(hooks_path, encoding="utf-8") as fh:
                return json.load(fh)

        def put(d):
            with open(hooks_path, "w", encoding="utf-8") as fh:
                json.dump(d, fh)

        def trust(gate_hash):
            """1:0 是閘門、2:0 是後面那個別人的 hook，兩個都已核可。"""
            with open(os.path.join(tmp, "config.toml"), "w", encoding="utf-8") as fh:
                for pos, value in (("1:0", gate_hash), ("2:0", "sha256:neighbour")):
                    fh.write("[hooks.state.'%s:pre_tool_use:%s']\ntrusted_hash = \"%s\"\n"
                             % (hooks_path, pos, value))

        first = {"matcher": "^Bash$", "hooks": [{"owner": "a", "type": "command", "command": "echo a"}]}
        last = {"hooks": [{"type": "command", "command": "echo last"}]}
        old_gate = {"matcher": ".*", "hooks": [{"owner": "claude-codex-path-gate", "type": "command",
                                                 "command": "python3 /old/codex_path_gate.py"}]}
        put({"hooks": {"PreToolUse": [first, old_gate, last]}})
        trust("sha256:old")

        r = run()
        pre = read()["hooks"]["PreToolUse"]
        check("升級 exit 0", r.returncode == 0, r.stderr)
        check("升級後前後的 hook 位置都沒變",
              len(pre) == 3 and pre[0] == first and pre[2] == last, json.dumps(pre))
        check("升級後閘門留在原位、內容已換",
              pre[1]["hooks"][0].get("owner") == "claude-codex-path-gate"
              and "/old/" not in pre[1]["hooks"][0]["command"], json.dumps(pre[1]))
        check("位置沒變就不警告", "位置變了" not in r.stdout, r.stdout)

        # 沒有基準檔的機器也不能把舊核可當成對新內容的核可；連跑兩次都要擋
        check("升級後、重新核可前 probe 回 3", run("--probe").returncode == 3)
        check("第二次 probe 仍回 3", run("--probe").returncode == 3)

        snapshot, files = read(), sorted(os.listdir(tmp))
        r = run()
        check("內容相同時重跑不改檔也不留新備份",
              r.returncode == 0 and read() == snapshot and sorted(os.listdir(tmp)) == files, r.stdout)
        check("重跑安裝器不會把未核可洗成已核可", run("--probe").returncode == 3)

        trust("sha256:new")
        check("重新核可後 probe 回 0", run("--probe").returncode == 0)

        # 退回原本核可過的內容：雜湊本來就對得上，不該被一直擋著
        approved = read()
        d = read()
        d["hooks"]["PreToolUse"][1]["hooks"][0]["command"] = "python3 /old/codex_path_gate.py"
        put(d)
        check("被改成別的內容時 probe 回 3", run("--probe").returncode == 3)
        run()
        check("裝回核可過的內容後 probe 回 0",
              read() == approved and run("--probe").returncode == 0)

        r = run("--uninstall")
        check("移除使後面的 hook 移位時列出來", "2:0 → 1:0" in r.stdout and "echo last" in r.stdout, r.stdout)

        # 裝進別人用過的位置：那個位置留下的雜湊不是核可閘門
        os.unlink(seen_file)
        put({"hooks": {"PreToolUse": [first]}})
        run()
        check("裝進留有舊雜湊的位置，probe 回 3",
              run("--probe").returncode == 3 and run("--probe").returncode == 3)

        # 核可後沒跑過 probe 就移除再裝回：核可其實有效，但程式無從得知 → 先擋，由使用者確認
        put({"hooks": {"PreToolUse": [first, old_gate]}})
        os.unlink(seen_file)
        run()
        os.unlink(seen_file)
        run("--uninstall")
        run()
        check("來源不明的核可先當作未核可", run("--probe").returncode == 3)
        check("使用者確認後 probe 回 0",
              run("--confirm-trust").returncode == 0 and run("--probe").returncode == 0)
        trust("")
        check("codex 沒有核可紀錄時不能確認", run("--confirm-trust").returncode == 1)

        # 記不下「待核可」就不能發布新內容，否則重跑會因內容相同而直接返回
        trust("sha256:old")
        put({"hooks": {"PreToolUse": [first, old_gate, last]}})
        blocker = os.path.join(tmp, "blocker")
        open(blocker, "w").close()
        env["CODEX_GATE_SEEN_FILE"] = os.path.join(blocker, "seen.json")
        snapshot = read()
        r = run()
        check("基準寫不進去時安裝失敗、hooks.json 不變",
              r.returncode == 1 and read() == snapshot, "rc=%s %s" % (r.returncode, r.stderr))
        env["CODEX_GATE_SEEN_FILE"] = seen_file
        cfg_path = os.path.join(tmp, "config.toml")
        with open(cfg_path, "w", encoding="utf-8") as fh:
            fh.write("[壞掉的 toml")
        check("讀不到核可狀態時安裝失敗、hooks.json 不變",
              run().returncode == 1 and read() == snapshot)
        trust("sha256:old")
        check("排除後重跑可以完成",
              run().returncode == 0 and read() != snapshot and run("--probe").returncode == 3)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _load_installer():
    """以模組方式載入安裝器，好直接驗內部函式的契約。"""
    import importlib.util
    path = os.path.join(SCRIPTS, "install_codex_path_gate.py")
    spec = importlib.util.spec_from_file_location("_gate_installer", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def trust_tests():
    """信任判讀與基準檔。

    這一組全是 2026-09-14 的回歸：前兩條是「第三輪修好的東西，被第三輪自己弄壞」。
    """
    print("\n[10. 信任判讀與基準檔]")
    m = _load_installer()
    tmp = os.path.realpath(tempfile.mkdtemp(prefix="path_gate_trust."))
    try:
        hooks_path = os.path.join(tmp, "hooks.json")
        with open(hooks_path, "w", encoding="utf-8") as fh:
            json.dump({"hooks": {"PreToolUse": [
                {"matcher": ".*", "hooks": [{"owner": "claude-codex-path-gate",
                                             "type": "command", "command": "x"}]}]}}, fh)
        cfg_path = os.path.join(tmp, "config.toml")
        # TOML 的單引號是字面字串，不做跳脫——Windows 路徑直接放進去就對
        # （雙引號字串才要把每個反斜線寫成兩個）。
        key = "%s:pre_tool_use:0:0" % hooks_path

        old_env = os.environ.get("CODEX_GATE_REQUIRE_TRUST")
        os.environ["CODEX_GATE_REQUIRE_TRUST"] = "1"

        def report():
            """回傳 (problems, 例外字串)。例外要抓住——crash 本身就是被測的症狀。"""
            try:
                return m._trust_report(hooks_path, [(0, 0)])[1], ""
            except Exception as exc:        # noqa: BLE001 - 正是要抓住它
                return [], "%s: %s" % (type(exc).__name__, exc)

        try:
            # ---------- A0：完全沒有信任項目時，要回報，不是 crash ----------
            # 2026-09-14 加型別檢查時把 `if entry is None:` 這個判斷句換掉，於是
            # 「尚未受信任」變成 continue 後面的死碼，entry 為 None 就 AttributeError。
            # **那是全新機器的預設狀態**，不是邊角案例：使用者會拿到 traceback，
            # 而對外宣告的「未就緒＝exit 3」當場失效。
            with open(cfg_path, "w", encoding="utf-8") as fh:
                fh.write("[hooks.state.'someone/else:pre_tool_use:9:9']\n"
                         'trusted_hash = "abc"\n')
            problems, crashed = report()
            check("完全未受信任時回報問題而不是 crash",
                  not crashed and any("尚未在 codex 中受信任" in x for x in problems),
                  crashed or repr(problems))

            # ---------- 信任項目型別不對，同樣是回報 ----------
            with open(cfg_path, "w", encoding="utf-8") as fh:
                fh.write("[hooks.state]\n'%s' = 42\n" % key)
            problems, crashed = report()
            check("信任項目不是表時回報問題而不是 crash",
                  not crashed and any("不是表" in x for x in problems),
                  crashed or repr(problems))
        finally:
            if old_env is None:
                os.environ.pop("CODEX_GATE_REQUIRE_TRUST", None)
            else:
                os.environ["CODEX_GATE_REQUIRE_TRUST"] = old_env

        # ---------- A1：暫存檔名唯一，不得踩到別人的 ----------
        # 舊寫法固定用 SEEN_FILE + ".tmp"，兩個 codex 同時跑會互相蓋掉：
        # os.replace 保證「不會讀到半個檔」，不保證「兩個寫入者不打架」。
        # 這裡放一個假裝是別的行程正在寫的檔，要求它原封不動。
        m.SEEN_FILE = os.path.join(tmp, "seen.json")
        sentinel = m.SEEN_FILE + ".tmp"
        with open(sentinel, "w", encoding="utf-8") as fh:
            fh.write("另一個行程寫到一半的內容")
        m._fingerprint_check(hooks_path, {"trusted_hash": "abc"}, 0, 0)
        with open(sentinel, encoding="utf-8") as fh:
            survived = "另一個行程" in fh.read()
        # 標題只講它證明得了的事。原本寫「併發安全」是誇大：這條只證明沒寫死
        # `.tmp` 這個名字，沒有證明多行程互斥（2026-09-14 審查指出）。
        # 真正的互斥由 _HooksLock 負責，下面那條分開驗。
        check("不覆寫固定名稱的暫存檔", survived,
              "sentinel 被蓋掉：%s" % os.listdir(tmp))
        check("基準檔本身有寫出來", os.path.isfile(m.SEEN_FILE), os.listdir(tmp))
        check("成功路徑不留暫存碎片",
              not [f for f in os.listdir(tmp) if f.startswith("seen.json.")
                   and f != "seen.json.tmp"], os.listdir(tmp))

        # ---------- A2：寫不進去時要回報降級，不是靜悄悄 ----------
        # ---------- A2：寫不進去時要回報降級 ----------
        # **這條原本是假綠燈。** SEEN_FILE 指向寫不進去的地方時，seen_fp 必定為空，
        # 於是 degraded 早在 makedirs 之前就被「首次執行」塞了一筆——就算把整個
        # except OSError 區塊刪掉，bool(degraded) 照樣是 True（2026-09-14 審查指出）。
        # 改成**比對降級原因的內容**，而不是「有沒有降級」。
        blocker = os.path.join(tmp, "blocker")
        with open(blocker, "w", encoding="utf-8") as fh:
            fh.write("我是檔案不是目錄")     # makedirs 會拋 NotADirectoryError
        m.SEEN_FILE = os.path.join(blocker, "seen.json")
        _msgs, _problems, degraded = m._fingerprint_check(
            hooks_path, {"trusted_hash": "abc"}, 0, 0)
        check("基準寫不進去時，降級原因講的是寫入失敗",
              any("寫不進" in d for d in degraded), repr(degraded))

        # ---------- 鍵要含 (i, j)：兩個閘門項目不得互相覆蓋 ----------
        # 只用 hooks_path 當鍵的話，第二項會蓋掉第一項的基準，
        # 下次比對就誤報「內容被改寫」。
        with open(hooks_path, "w", encoding="utf-8") as fh:
            json.dump({"hooks": {"PreToolUse": [
                {"matcher": ".*", "hooks": [
                    {"owner": "claude-codex-path-gate", "type": "command", "command": "x"},
                    {"owner": "claude-codex-path-gate", "type": "command", "command": "y"}]}]}}, fh)
        m.SEEN_FILE = os.path.join(tmp, "seen2.json")
        m._fingerprint_check(hooks_path, {"trusted_hash": "abc"}, 0, 0)
        m._fingerprint_check(hooks_path, {"trusted_hash": "abc"}, 0, 1)
        with open(m.SEEN_FILE, encoding="utf-8") as fh:
            saved = json.load(fh)
        check("兩個閘門項目各留各的基準", len(saved) == 2, list(saved))
        # 再跑第一項：內容沒變過，不該冒出「被改寫」的判定。
        _msgs, problems, _deg = m._fingerprint_check(
            hooks_path, {"trusted_hash": "abc"}, 0, 0)
        check("第二項的基準不會讓第一項誤報被改寫", not problems, repr(problems))

        # ---------- 純檔名（dirname 為空）也要寫得進去 ----------
        # Windows 的 os.makedirs("") 會拋 FileNotFoundError。
        old_cwd = os.getcwd()
        os.chdir(tmp)
        try:
            m.SEEN_FILE = "bare_seen.json"
            _msgs, _problems, degraded = m._fingerprint_check(
                hooks_path, {"trusted_hash": "abc"}, 0, 0)
            check("SEEN_FILE 是純檔名時仍寫得進去",
                  os.path.isfile(os.path.join(tmp, "bare_seen.json"))
                  and not any("寫不進" in d for d in degraded), repr(degraded))
        finally:
            os.chdir(old_cwd)

        # ---------- 回傳契約本身要被驗到 ----------
        # 前面每條測試都只取自己要的那一格，於是「三元組變成兩元組」這種回歸
        # 不會有任何一條測試變紅（2026-09-14 審查指出）。明著驗長度與型別。
        m.SEEN_FILE = os.path.join(tmp, "seen3.json")
        got = m._fingerprint_check(hooks_path, {"trusted_hash": "abc"}, 0, 0)
        check("_fingerprint_check 回三元組且每格都是 list",
              isinstance(got, tuple) and len(got) == 3
              and all(isinstance(x, list) for x in got), repr(got))
        got = m._trust_report(hooks_path, [(0, 0)])
        check("_trust_report 回三元組且每格都是 list",
              isinstance(got, tuple) and len(got) == 3
              and all(isinstance(x, list) for x in got), repr(got))

        # ---------- mkstemp 之後的例外清理路徑 ----------
        # A2 在 makedirs 就失敗，根本進不到 mkstemp；那段清理程式碼至今沒被執行過。
        # 這裡讓 json.dump 拋例外（塞一個序列化不了的值），驗證暫存檔不會留下來。
        m.SEEN_FILE = os.path.join(tmp, "seen4.json")
        real_dump = m.json.dump

        def _boom(*_a, **_k):
            raise TypeError("故意讓序列化失敗")

        m.json.dump = _boom
        try:
            raised = ""
            try:
                m._fingerprint_check(hooks_path, {"trusted_hash": "abc"}, 0, 0)
            except TypeError as exc:
                raised = str(exc)
        finally:
            m.json.dump = real_dump
        leftovers = [f for f in os.listdir(tmp) if f.startswith("seen4.json.")]
        check("序列化失敗時不留暫存碎片", raised and not leftovers,
              "raised=%r leftovers=%r" % (raised, leftovers))
        check("序列化失敗時不會留下鎖檔",
              not os.path.exists(m.SEEN_FILE + ".lock"), os.listdir(tmp))

        # ---------- 建不了鎖檔時要降級，不是把例外丟出去 ----------
        # 唯讀目錄下 makedirs(exist_ok=True) 會成功（目錄本來就在），而建鎖檔的
        # os.open 拋 PermissionError。只接 SystemExit 的話那個例外一路逃到 probe，
        # 把「降級」變成 traceback 與 exit 1——與本組第一條測的是同一個形狀。
        m.SEEN_FILE = os.path.join(tmp, "seen5.json")
        real_os_open = os.open

        def _deny_lock(path, *a, **k):
            if str(path).endswith(".lock"):
                raise PermissionError(13, "Permission denied")
            return real_os_open(path, *a, **k)

        os.open = _deny_lock
        try:
            crashed, degraded = "", []
            try:
                _msgs, _problems, degraded = m._fingerprint_check(
                    hooks_path, {"trusted_hash": "abc"}, 0, 0)
            except Exception as exc:      # noqa: BLE001 - 正是要抓住它
                crashed = "%s: %s" % (type(exc).__name__, exc)
        finally:
            os.open = real_os_open
        check("建不了鎖檔時回報降級而不是拋例外",
              not crashed and any("鎖檔" in d for d in degraded),
              crashed or repr(degraded))

        # ---------- 舊鍵格式要被「接手」，不是被丟掉 ----------
        # 只清掉舊鍵的話，升級當下就沒有基準可比，下一次走「首次執行」分支
        # ——等於白白放過一次改寫偵測（2026-09-14 審查列為 High）。
        m.SEEN_FILE = os.path.join(tmp, "seen6.json")
        legacy_key = os.path.normcase(os.path.realpath(hooks_path))
        real_fp = m._entry_fingerprint(hooks_path, 0, 0)
        with open(m.SEEN_FILE, "w", encoding="utf-8") as fh:
            json.dump({legacy_key: {"fingerprint": real_fp,
                                    "trusted_hash": "OLD"}}, fh)
        # 內容沒變、trusted_hash 沒變 → 不該有任何「被改寫」的判定，
        # 也不該因為「首次執行」而降級：舊基準已經接手了。
        _msgs, problems, degraded = m._fingerprint_check(
            hooks_path, {"trusted_hash": "OLD"}, 0, 0)
        check("舊鍵的基準會被接手（不報首次執行）",
              not problems and not any("首次執行" in d for d in degraded),
              "problems=%r degraded=%r" % (problems, degraded))
        with open(m.SEEN_FILE, encoding="utf-8") as fh:
            after = json.load(fh)
        check("接手之後舊鍵被清掉、只留新鍵",
              list(after) == ["%s:0:0" % legacy_key], list(after))

        # 接手要真的保留偵測力：改掉內容而 trusted_hash 不變 → 必須判定被改寫。
        m.SEEN_FILE = os.path.join(tmp, "seen7.json")
        with open(m.SEEN_FILE, "w", encoding="utf-8") as fh:
            json.dump({legacy_key: {"fingerprint": "不一樣的指紋",
                                    "trusted_hash": "OLD"}}, fh)
        _msgs, problems, _deg = m._fingerprint_check(
            hooks_path, {"trusted_hash": "OLD"}, 0, 0)
        check("接手來的基準仍抓得出內容被改寫",
              any("被改寫過" in x for x in problems), repr(problems))

        # ---------- 每一條回傳路徑都要是三元組 ----------
        # 原本只驗了「可寫、拿得到鎖」那條正常路徑；退化最可能發生在邊界分支上
        # （2026-09-14 審查指出）。
        def _arity(label, fn):
            got = fn()
            check("回傳契約：%s" % label,
                  isinstance(got, tuple) and len(got) == 3
                  and all(isinstance(x, list) for x in got), repr(got))

        bad_hooks = os.path.join(tmp, "not_json.json")
        with open(bad_hooks, "w", encoding="utf-8") as fh:
            fh.write("{壞掉的 JSON")
        m.SEEN_FILE = os.path.join(tmp, "seen8.json")
        _arity("算不出指紋",
               lambda: m._fingerprint_check(bad_hooks, {"trusted_hash": "a"}, 0, 0))
        m.SEEN_FILE = os.path.join(blocker, "seen.json")
        _arity("目錄建不出來",
               lambda: m._fingerprint_check(hooks_path, {"trusted_hash": "a"}, 0, 0))
        m.SEEN_FILE = os.path.join(tmp, "seen9.json")
        with open(m.SEEN_FILE, "w", encoding="utf-8") as fh:
            fh.write("[]")            # 合法 JSON 但不是表＝毀損
        _arity("基準檔毀損",
               lambda: m._fingerprint_check(hooks_path, {"trusted_hash": "a"}, 0, 0))

        # 本輪新增的兩條鎖相關分支，以及改寫偵測的提前 return 與寫入失敗，
        # 原本都不在「每一條回傳路徑」的涵蓋裡——那句註解當時是誇大的
        # （2026-09-14 審查指出）。補齊，順便讓那句話變成真的。
        m.SEEN_FILE = os.path.join(tmp, "seen10.json")
        os.open = _deny_lock
        try:
            _arity("建不了鎖檔",
                   lambda: m._fingerprint_check(hooks_path, {"trusted_hash": "a"}, 0, 0))
        finally:
            os.open = real_os_open

        m.SEEN_FILE = os.path.join(tmp, "seen11.json")
        with open(m.SEEN_FILE + ".lock", "w", encoding="utf-8") as fh:
            fh.write("%d %f" % (os.getpid(), 9e9))   # 未來時間＝不會被當成殘留
        try:
            _arity("搶不到鎖（逾時）",
                   lambda: m._fingerprint_check(hooks_path, {"trusted_hash": "a"}, 0, 0))
        finally:
            os.unlink(m.SEEN_FILE + ".lock")

        m.SEEN_FILE = os.path.join(tmp, "seen12.json")
        with open(m.SEEN_FILE, "w", encoding="utf-8") as fh:
            json.dump({"%s:0:0" % legacy_key: {
                "fingerprint": "對不上的指紋", "trusted_hash": "SAME",
                "hooks_path": legacy_key}}, fh)
        _arity("偵測到被改寫（提前 return）",
               lambda: m._fingerprint_check(hooks_path, {"trusted_hash": "SAME"}, 0, 0))

        # 寫入失敗：把 SEEN_FILE 本身做成目錄，os.replace 就過不去。
        m.SEEN_FILE = os.path.join(tmp, "seen13.json")
        os.makedirs(os.path.join(m.SEEN_FILE, "占位"))
        _arity("寫入基準失敗",
               lambda: m._fingerprint_check(hooks_path, {"trusted_hash": "a"}, 0, 0))

        # ---------- 別份 hooks.json 的舊鍵不得被誤刪 ----------
        # 接手是局部的（只接當前這份），刪除若是全域的，別份設定的舊鍵會在它自己
        # 還沒跑過之前就被刪掉——接不到卻刪得掉（2026-09-14 審查列為 High）。
        other_hooks = os.path.join(tmp, "other_hooks.json")
        with open(other_hooks, "w", encoding="utf-8") as fh:
            json.dump({"hooks": {"PreToolUse": []}}, fh)
        other_key = os.path.normcase(os.path.realpath(other_hooks))
        m.SEEN_FILE = os.path.join(tmp, "seen14.json")
        with open(m.SEEN_FILE, "w", encoding="utf-8") as fh:
            json.dump({other_key: {"fingerprint": "別人的", "trusted_hash": "X"}}, fh)
        m._fingerprint_check(hooks_path, {"trusted_hash": "abc"}, 0, 0)
        with open(m.SEEN_FILE, encoding="utf-8") as fh:
            after = json.load(fh)
        check("別份 hooks.json 的舊鍵不會被誤刪", other_key in after, list(after))

        # ---------- 兩個閘門項目時不得接手（會接到別人的指紋）----------
        m.SEEN_FILE = os.path.join(tmp, "seen15.json")
        with open(m.SEEN_FILE, "w", encoding="utf-8") as fh:
            json.dump({legacy_key: {"fingerprint": "第一項的指紋",
                                    "trusted_hash": "SAME"}}, fh)
        _msgs, problems, degraded = m._fingerprint_check(
            hooks_path, {"trusted_hash": "SAME"}, 0, 0, sole=False)
        check("多個閘門項目時不接手舊基準（寧可漏偵測也不誤擋）",
              not problems and any("首次執行" in d for d in degraded),
              "problems=%r degraded=%r" % (problems, degraded))
        with open(m.SEEN_FILE, encoding="utf-8") as fh:
            after = json.load(fh)
        check("沒接手時舊鍵也不刪（否則同樣是丟資料）", legacy_key in after, list(after))

        # ---------- 殘缺紀錄擋住接手時，舊鍵同樣不得被刪 ----------
        # 接手的條件若寫成「這個 slot 沒有紀錄」，一筆是 dict、truthy、卻沒有
        # fingerprint 的殘缺紀錄就會擋下接手，而清理照樣刪掉舊鍵——接不到卻刪得掉，
        # 和跨設定那條 High 是同一個縫，只是入口不同（2026-09-14 審查指出）。
        m.SEEN_FILE = os.path.join(tmp, "seen16.json")
        with open(m.SEEN_FILE, "w", encoding="utf-8") as fh:
            json.dump({
                legacy_key: {"fingerprint": real_fp, "trusted_hash": "OLD"},
                "%s:0:0" % legacy_key: {"殘缺": True},      # 有紀錄，但沒有基準
            }, fh)
        _msgs, problems, _deg = m._fingerprint_check(
            hooks_path, {"trusted_hash": "OLD"}, 0, 0)
        with open(m.SEEN_FILE, encoding="utf-8") as fh:
            after = json.load(fh)
        check("殘缺紀錄不擋接手（改看有沒有可用基準）",
              not problems and not any("首次執行" in d for d in _deg),
              "problems=%r degraded=%r" % (problems, _deg))
        check("接手成功後舊鍵才被清掉", legacy_key not in after, list(after))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    tmp = os.path.realpath(tempfile.mkdtemp(prefix="path_gate_test."))
    ws = os.path.join(tmp, "workspace")
    outside = os.path.join(tmp, "outside")
    os.makedirs(os.path.join(ws, "sub"))
    os.makedirs(outside)
    open(os.path.join(ws, "sub", "inner.png"), "w").close()
    inside_file = os.path.join(ws, "a.png")
    outside_file = os.path.join(outside, "secret.png")
    open(inside_file, "w").close()
    open(outside_file, "w").close()
    try:
        gate_tests(ws, outside, inside_file, outside_file)
        installer_tests()
        interpreter_record_tests()
        hooks_file_safety_tests()
        upgrade_tests()
        trust_tests()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    print("\n" + "=" * 40)
    print("通過 %d／失敗 %d／跳過 %d" % (PASS, FAIL, len(SKIPPED)))
    if SKIPPED:
        print("跳過（這些性質在本機沒有被驗證，不要當成通過）：")
        for n in SKIPPED:
            print("  - %s" % n)
    if FAIL:
        print("失敗案例：")
        for n in FAILED:
            print("  - %s" % n)
        return 1
    print("全部通過。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
