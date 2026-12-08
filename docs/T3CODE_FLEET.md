# T3 Code across the fleet

Desktops (`computerone`, `portatilo`) run local T3 Code backends and can link to `serverone` via **Settings -> Labs -> Linked environments** using a pairing link from [`T3CODE_SERVER.md`](T3CODE_SERVER.md). Never put pairing links or credentials into `agent-config`.

## Providers and profiles

Keep Pi as the default; enable Claude Code, Codex, OpenCode, and Antigravity once per backend in **Settings -> Providers**:

- **serverone:** binaries are under `/bin`; sign in as UID `5021` with `HOME=/home/t3` (`~/.claude`, `~/.codex`, `~/.gemini`).
- **desktops:** binaries are under `~/.local/libexec/t3code-providers`; profiles live under `~/.t3/profiles/{pi,claude,codex,opencode,antigravity}` (separate from standalone CLIs). For Codex, use **Configure manually** and trust the `direnv@billy-local` hook via `/hooks`. For OpenCode, leave Server URL empty.

## Shared instructions and skills

- Edit `/agent-config/AGENTS.md` (`serverone`) or `~/agent-config/AGENTS.md` (desktops; Syncthing folder `cjkpa-hypdt`). The publisher ([`services/agent-runtime/t3-skills.py`](../services/agent-runtime/t3-skills.py), tested by `checks.x86_64-linux.t3-skills`) links it into each managed profile (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`).
- Managed skills under `agent-config/skills/<name>/SKILL.md` require both `harness` (`pi`, `claude-code`, `codex`, `opencode`, `antigravity`, or `all`) and `machine` (`serverone`, `computerone`, `portatilo`, or `all`). Missing or invalid fields keep a skill hidden. `machine` selects the backend host.
- Changes propagate within ~5s; use `/t3-reload` on Pi or reopen sessions to refresh cached discovery.
- Desktop direnv auto-approves `.envrc` strictly below `~/.t3/worktrees/`.
