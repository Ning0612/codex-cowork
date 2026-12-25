# Installing codex-cowork (for agents)

The user asked you to install this skill. Follow the steps in order, and talk to the user in their own language.
People who want to install it by hand should read the [README](README.md#install) instead.

- You cannot do the steps marked **USER** for them. Stop, tell the user exactly what to do, and continue only after they say it is done.
- If a command fails, stop and report the original output. Do not work around it.
- If a tool is missing, say what is missing and how you would install it, and install it only after the user agrees.

## 1. Get the files

The commands below use Claude Code's skills directory, `~/.claude/skills`. If you are another agent, use the directory you load skills from instead, in every step.

- `~/.claude/skills/codex-cowork` does not exist:
  `git clone https://github.com/Ning0612/codex-cowork.git ~/.claude/skills/codex-cowork`.
- It already exists: do not overwrite or delete it. If you cloned it just now, go on. If `git remote get-url origin` there
  points to this repo and `git status --short` prints nothing, ask the user, run `git pull --ff-only` (being up to date already is fine) and go on. Otherwise stop and tell the user what you found.

## 2. Check the environment

All of these must hold. On Windows, run everything in Git Bash; if there is no `python3`, use `python` in every later step too.

| Needed | How to check |
|---|---|
| `bash`, `git`, `jq` | `command -v bash git jq` prints three lines |
| GNU `timeout` | `command -v timeout` or `command -v gtimeout` prints a path. If neither does on macOS, `coreutils` is not installed (`brew install coreutils`) |
| Codex CLI, logged in | `codex login status`. If not logged in, stop. **USER**: run `codex login` |
| Python 3.11 or later | `python3 --version`. Homebrew, python.org and system pythons are all fine, but not a virtual environment (the installer refuses one) and its path has no spaces |

## 3. Install the path gate

Tell the user what is about to change, and run this only after they agree:

- A hook is added to `~/.codex/hooks.json` (or the one under `CODEX_HOME` if that is set). It keeps codex's built-in file tools from opening files outside the project. It does not cover shell commands.
  Existing hooks are kept. If the file already exists it is backed up first, and the backup path is printed.
- The path of this python is recorded in `~/.claude/.python-interpreter` (a working record that already exists is left alone).
- Later, the check in step 5 stores a fingerprint of the gate in `~/.claude/.gate-trust-seen`, to notice a gate that was changed but not approved again.

```bash
python3 ~/.claude/skills/codex-cowork/scripts/install_codex_path_gate.py
```

The exit code must be 0. The script prints Chinese. If it lists other hooks whose position changed (「位置變了」), note them: they need approval in the next step too.

## 4. Approve the gate (**USER**)

Ask the user to open a **new** interactive `codex`, type `/hooks`, and approve the entry labelled 「檢查路徑範圍…」 ("checking path scope"),
plus any other hooks listed in the previous step.

The point of this step is that a person sees what will run. Do not operate it for the user, do not edit codex's trust settings yourself,
do not run `--confirm-trust`, and do not use `--dangerously-bypass-hook-trust`.

## 5. Verify

Run this only after the user says the hook is approved:

```bash
python3 ~/.claude/skills/codex-cowork/scripts/install_codex_path_gate.py --probe
```

| Exit code | Meaning |
|---|---|
| 0 | Installed |
| 5 | Installed and working, but the script could not tell whether the gate was changed after approval; it prints why. Normal the first time. Tell the user if it keeps happening |
| 3 | Not ready, most likely not approved. Go back to step 4. If `/hooks` already shows it as Active, ask the **USER** to run the same script with `--confirm-trust` |
| Anything else | Stop, report the output, and see [references/troubleshooting.md](references/troubleshooting.md) |

### Optional: check lockdown on this codex version

Reviews run with codex's tools turned off ("lockdown"), which depends on codex internals. Until this machine has passed the check for its codex version,
every review prints a warning that includes 「升版後請重跑實測」. This can wait until that warning shows up. To run the check, ask the user first (it calls codex twice, takes 1 to 3 minutes and uses their quota), then run:

```bash
bash ~/.claude/skills/codex-cowork/scripts/codex_lockdown_probe.sh
```

Exit code 0: it holds, and the warning goes away. 1: lockdown does not hold on this version; tell the user not to rely on it. 2: no verdict; report the output.

## 6. Report

Tell the user where the skill is, which files changed, where the backups are (none if the file did not exist before), and the exit code of the check. Then tell them:

- From now on, "ask codex to review this diff" or "let codex implement this" will use it. If nothing happens, restart the agent.
- With `CODEX_LOCKDOWN=0` or in implement mode, codex's shell commands can read files outside the project.
- What they send for review, and what codex reads, goes to the model provider set in codex (OpenAI by default). Credentials and material under NDA must not be sent.
- To remove the skill, run the installer with `--uninstall` first and delete the directory afterwards. In the other order, codex blocks every tool call.
