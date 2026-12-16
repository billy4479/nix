# T3 Code across the fleet

Desktops (`computerone`, `portatilo`) run local T3 Code backends and can link to `serverone` via **Settings -> Labs -> Linked environments** using a pairing link from [`T3CODE_SERVER.md`](T3CODE_SERVER.md). Never put pairing links or credentials into `agent-config`.

## Providers and profiles

Keep Pi as the default; enable Claude Code, Codex, OpenCode, and Antigravity once per backend in **Settings -> Providers**:

- **serverone:** binaries are under `/bin`; sign in as UID `5021` with `HOME=/home/t3` (`~/.claude`, `~/.codex`, `~/.gemini`).
- **desktops:** binaries are under `~/.local/libexec/t3code-providers`; profiles live under `~/.t3/profiles/{pi,claude,codex,opencode,antigravity}` (separate from standalone CLIs). For Codex, use **Configure manually** and trust the `direnv@billy-local` hook via `/hooks`. For OpenCode, leave Server URL empty.

## Shared instructions and skills

- Edit `/agent-config/instructions/AGENTS.md` (`serverone`) or `~/agent-config/instructions/AGENTS.md` (desktops; Syncthing folder `cjkpa-hypdt`). The publisher ([`services/agent-runtime/t3-skills.py`](../services/agent-runtime/t3-skills.py), tested by `checks.x86_64-linux.t3-skills`) links it into each managed profile (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`).
- Skills are managed in the `agent-config` git repo: local skills live under `skills/<name>/`, upstream skill repos under `submodules/`, and `skills.toml` declares which skills go to which machines and harnesses. Run `./build.py` inside `agent-config` to rebuild the relative symlink farm under `out/<machine>/<harness>/` (gitignored, synced via Syncthing).
- The publisher mirrors `agent-config/out/<machine>/<harness>/` (plus the Nix-packaged `agent-browser` on `serverone`) into each managed profile. Changes propagate within ~5s; use `/t3-reload` on Pi or reopen sessions to refresh cached discovery.
- Desktop direnv auto-approves `.envrc` strictly below `~/.t3/worktrees/`.
