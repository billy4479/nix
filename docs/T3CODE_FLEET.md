# T3 Code across the fleet

The Home Manager configurations for `computerone` and `portatilo` install the
T3 Code application-menu entry. Each runs its own loopback backend against local
workspaces. To also use `serverone`, add a linked environment in T3 and redeem a
native pairing link generated as described in [the server guide](T3CODE_SERVER.md).
You may need Settings → Labs → Linked environments. Do not copy pairing links or
credentials into the shared configuration.

## Providers

Keep Pi as the default. Enable the other four in **Settings → Providers** once
per backend and sign in locally. Fresh settings are seeded with these binary
paths; existing settings are not rewritten. In an existing instance, set the
binary paths explicitly to avoid picking up another login-shell installation.

| Provider | Binary name | Setup |
| --- | --- | --- |
| Pi | `pi` | Run `/login` in the matching Pi profile. |
| Claude Code | `claude` | Sign in with `claude auth login` using the matching `CLAUDE_CONFIG_DIR`. |
| Codex | `codex` | Use **Configure manually**, not a T3-managed runtime. Sign in with `codex login` using the matching `CODEX_HOME`. |
| OpenCode | `opencode` | Leave Server URL empty. Use the same wrapped binary for `auth login`. |
| Antigravity | `agy` | Set the binary path explicitly and use the T3 sign-in flow. |

On serverone, the binaries are under `/bin`; authenticate as the container user
with `HOME=/home/t3`. Use the default user homes for the provider settings
(`~/.claude`, `~/.codex`, and `~/.gemini` respectively). On desktops, use the
absolute paths under `~/.local/libexec/t3code-providers`; T3 inherits
`PI_CODING_AGENT_DIR`, `CLAUDE_CONFIG_DIR`, and `CODEX_HOME` from the launcher
under `~/.t3/profiles/{pi,claude,codex}`. Use those same values if signing in via a
terminal. For an existing desktop Antigravity instance, set its `HOME` environment
variable to the absolute path of `~/.t3/profiles/antigravity` to keep T3's profile
and skill discovery separate from the standalone CLI. Desktop profiles should
not point to standalone configuration directories.

## Shared instructions

Edit `/agent-config/AGENTS.md` on serverone or `~/agent-config/AGENTS.md` on a
synced desktop. The T3 publisher links that one file into the managed profiles:
`AGENTS.md` for Pi, Codex, and OpenCode, `CLAUDE.md` for Claude Code, and
`GEMINI.md` for Antigravity. This is independent of skill allowlists. Existing
local instruction files are preserved and reported as conflicts. Custom
provider profile paths are not managed. Reopen sessions to pick up changes.

## Skills

Edit the shared library at `/agent-config/skills` on serverone or
`~/agent-config/skills` on a desktop. `computerone` already uses the two-way
Syncthing folder `cjkpa-hypdt`. Verify the server has that folder at
`/var/syncthing/Sync/agent-config`; add or verify `portatilo` on the same folder
at `~/agent-config` using the Syncthing UI. Back up any populated laptop
destination before accepting it. Only the source is synchronized, not
credentials, generated views, or direnv trust.

Each managed `SKILL.md` needs both fields:

```yaml
---
name: example
description: Use when working on example tasks.
harness: [pi, claude-code, codex]
machine: [computerone, portatilo]
---
```

Each field accepts `all`, a single ID, or a YAML list. Harness IDs are `pi`,
`claude-code`, `codex`, `opencode`, and `antigravity`. Machine IDs are `serverone`,
`computerone`, and `portatilo`. Both fields must match. Missing or invalid fields
keep a skill hidden. `machine` selects the backend host, not the client host.
Existing shared skills initially have `harness: all` and `machine: serverone`;
the package-provided `agent-browser` skill follows that same policy.

Allowlist changes are picked up within about five seconds of reaching the
machine. Reload or reopen a session if its harness caches discovery. On Pi, use
`/t3-reload`. The filter controls T3's managed global skill discovery, not file
access or project, built-in, or plugin skill discovery. `exec-in-container`
remains project-local; standalone desktop providers do not get the T3 skill views.

## Direnv trust

On `computerone` and `portatilo`, the Home Manager direnv wrapper automatically
approves `.envrc` files below `~/.t3/worktrees/`. Other locations keep normal
manual approval. On `serverone`, the container also auto-approves locations
below `/workspace/`. Neither policy approves an `.envrc` at the trust root
itself or follows symlinks outside the trusted roots.

## Build and validate

```sh
nix build --no-link '.#homeConfigurations.billy@computerone.activationPackage' \
  '.#homeConfigurations.billy@portatilo.activationPackage'
nix build --no-link .#checks.x86_64-linux.t3-skills \
  .#checks.x86_64-linux.server-policy .#checks.x86_64-linux.agent-containers
```

After deployment and sign-in, test native discovery and T3's picker in a neutral
workspace. A Claude-only fixture should not appear in OpenCode. Toggle a fixture's
machine allowlist, wait for synchronization, and reopen the affected sessions.
