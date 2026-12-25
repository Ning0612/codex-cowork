# codex-cowork

English | [繁體中文](README.zh-TW.md)

[![Tests](https://github.com/Ning0612/codex-cowork/actions/workflows/tests.yml/badge.svg)](https://github.com/Ning0612/codex-cowork/actions/workflows/tests.yml)
[![Python](https://img.shields.io/badge/Python-3.11%2B-blue?logo=python&logoColor=white)](https://www.python.org/)
[![Platform](https://img.shields.io/badge/Platform-macOS%20%7C%20Linux%20%7C%20Windows-lightgrey)](#before-you-use-it)
[![License](https://img.shields.io/badge/License-MIT-green)](LICENSE)

An agent skill that brings in the [OpenAI Codex CLI](https://github.com/openai/codex) as a second or third pair of eyes, in two separate modes.
Any agent that can read a `SKILL.md` and run bash can use it: the agent you work with leads and decides, codex gives an independent view.
It helps most when the leading agent runs a different model family. For a third view, send the same material to [agy-cowork](https://github.com/Ning0612/agy-cowork) (Gemini) too.

| Mode | Entry point | Where codex can write |
|---|---|---|
| Review (default) | `scripts/codex_review.sh` | Nowhere |
| Implement | `scripts/codex_implement.sh` | Only the project directory you name and the system temp directories |

Each entry point has its mode hard-coded. No argument or environment variable can make a review writable.

## Project Status

Personal tool, built for my own daily reviews and maintained as I use it. Parameters and output may change between versions.
Independent project, not affiliated with or endorsed by OpenAI.

> The skill instructions, script messages and `maintenance/` notes are written in Traditional Chinese.
> Your agent reads them and answers in your language.

## Requirements

- [Codex CLI](https://github.com/openai/codex), logged in
- `bash`, `git`, `jq`
- GNU `timeout` (macOS: `brew install coreutils`)
- Python 3.11 or later (for the path gate)

## Install

### Let your agent install it (recommended)

Paste this into Claude Code, Codex or any other agent that can run commands:

```text
Install the codex-cowork agent skill for me: https://github.com/Ning0612/codex-cowork
Put it in your own skills directory (Claude Code: ~/.claude/skills/codex-cowork). If it is not there yet, clone the repo; if it is, do not overwrite it.
Then read INSTALL.md inside it and follow the steps.
Before you change my config files or install other software, tell me what will change and wait for my OK. Stop and wait for me at any step I have to do myself.
```

It follows [INSTALL.md](INSTALL.md) and explains things in your language. This skill installs a hook, so have a look at that file before you paste.

### Install it yourself

The commands on this page use Claude Code's skills directory. For another agent, replace `~/.claude/skills` with the directory that agent loads skills from.

```bash
git clone https://github.com/Ning0612/codex-cowork.git ~/.claude/skills/codex-cowork
python3 ~/.claude/skills/codex-cowork/scripts/install_codex_path_gate.py
```

You can replace the first line with `npx skills add Ning0612/codex-cowork -g -a claude-code` ([skills CLI](https://github.com/vercel-labs/skills); `-a` picks the agent),
but that **does not install the gate**, so you still need the second line. Reinstalling that way also deletes your records in `reviews/` and `impls/`.

Do not run the installer with a virtual environment's python: it records the path of the python you use in `~/.claude/.python-interpreter`,
and the gate keeps using that one (a working record that already exists is kept). Neither the python path nor the skill path may contain spaces.
On Windows, run everything in Git Bash, and use `python` if there is no `python3`.

Then, **yourself**, open a new interactive `codex`, type `/hooks`, and approve the entry labelled 「檢查路徑範圍…」 ("checking path scope").
This gate keeps codex's built-in file tools (such as the image viewer) from opening files outside the project. It is not a security boundary: shell commands are not covered (see [Before you use it](#before-you-use-it)).
Until you approve it, reviews only warn, and implement mode stops with exit 4.
If you move the skill, run the installer and approve the hook again.

To remove the skill, run the installer with `--uninstall` first, then delete the directory. **The order matters**: if the hook is still there but its script is gone,
codex blocks every tool call (seen with 0.179.0). If that happens, open `$CODEX_HOME/hooks.json` (`~/.codex/hooks.json` if `CODEX_HOME` is not set)
and delete the entry whose `owner` is `claude-codex-path-gate`.
Hooks you added after this one change position when it is removed, and codex then treats them as not approved and skips them.
The installer lists them; approve them again in `/hooks`.

## Usage

After installing, just tell your agent "ask codex to review this diff" or "let codex implement this". You can also run it directly:

```bash
CODEX_MODEL=luna CODEX_EFFORT=xhigh \
  bash ~/.claude/skills/codex-cowork/scripts/codex_review.sh 'Find the bugs in this diff' /tmp/change.diff
```

For parameters, the model table and how to read results, see [SKILL.md](SKILL.md). For implement mode, see [references/implement.md](references/implement.md).
For errors, see [references/troubleshooting.md](references/troubleshooting.md).

## Before you use it

- **Your content is sent to the model provider.** Do not send credentials or material under NDA.
- By default a review cannot even read files. It sees what you attach, plus the `AGENTS.md` files codex loads by itself. `CODEX_LOCKDOWN=0` lets it read the repo and run commands; it still cannot change files.
- **With `CODEX_LOCKDOWN=0`, and always in implement mode, codex can read files outside the project.** Its shell commands can open any file your account can read,
  and what it reads goes to the model provider. If that is a problem, stay with the default review, or run it from an account or container that holds nothing sensitive.
- The read-only and write limits depend on codex internals. After you upgrade codex, run the last two commands under [Tests](#tests) again. They use your codex quota.
- The full output of every call is kept in `reviews/` and `impls/` (the latest 20 each) and contains pieces of your code. Neither directory is under version control.
- It has mostly been used from Claude Code. Other agents should work, but have not been tested one by one.
- Tested in December 2026 with codex-cli 0.180.0 on macOS, on Windows 11 with Git Bash, and on Ubuntu 24.04 under WSL2.
  Other Linux distributions have not been tried.

## Tests

```bash
bash tests/run_offline.sh                  # everything that needs no login: costs nothing, does not touch your settings
                                           # (cases a platform cannot set up, such as symlinks in Git Bash, are skipped and say so)
bash tests/test_mode_isolation_e2e.sh      # calls the real codex: a review cannot write, implement writes only inside the project
bash scripts/codex_lockdown_probe.sh       # calls the real codex: a default review cannot read files, write or run commands
```

GitHub Actions runs `run_offline.sh` on Linux, macOS and Windows for every push to `main` and every pull request.

`maintenance/` holds maintenance notes: why it is built this way and which traps were found. You do not need them to use the skill.

## License

[MIT](LICENSE)
