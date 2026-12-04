# T3 Code on serverone

T3 Code runs at `https://t3code.internal.polpetta.online`, accessible only
through the tailnet. Container ID 27 (`10.0.1.27:3000`) uses UID 5021/GID 5000,
shared with workspace Syncthing. OpenChamber has been retired; its service,
package, web endpoint and daily GC timer are no longer configured. Existing
on-disk data is not deleted.

T3 comes from `packages/t3code`. The container ships Pi, Claude Code, Codex,
OpenCode, and Antigravity from the pinned Nix package set. Initial chat and
auxiliary generation selections use Pi's default model, with **Full access** tool
permissions. Existing provider settings are not reset. See [the fleet guide](T3CODE_FLEET.md)
for the other providers, desktop installation, and skill allowlists.

## Deployment and first login

Deployment, secrets and privileged host operations are Billy's responsibility.
Build validation does not deploy anything:

```sh
nix build .#nixosConfigurations.serverone.config.system.build.toplevel
nix build .#checks.x86_64-linux.agent-containers \
  .#checks.x86_64-linux.server-policy .#checks.x86_64-linux.shell-syntax \
  .#checks.x86_64-linux.agent-browser
```

After deployment, authenticate **inside t3code** as UID 5021, with
`HOME=/home/t3` and `PI_CODING_AGENT_DIR=/home/t3/.pi/agent`. Run `pi`, then
`/login`, open the authorization URL locally and follow the provider's URL/code
instructions. Select the model/thinking level through Pi/T3. Credentials and
old conversations from OpenCode are not imported.

For a real TTY, an administrator on serverone can use:

```sh
nerdctl exec -it --user 5021:5000 t3code /bin/pi
```

The restricted `exec-in-container` wrapper forwards stdin but has no TTY.
T3 uses native pairing rather than a development auth token. Inside t3code, create a pairing link with:

```sh
t3 auth pairing create --base-dir /home/t3/.t3 \
  --base-url https://t3code.internal.polpetta.online
```

Treat the output as a password. `serve` also prints pairing details at startup,
so restrict access to serverone's journal. Paired sessions survive recreation;
use T3 connection settings/auth CLI to revoke them. No new provider callback
port is published; the retired service's loopback-only 1455 mapping is removed. Determine
the chosen Pi provider's actual callback requirements before adding any mapping.

## Storage and isolation

- `/mnt/SSD/apps/t3code/home` mounts at `/home/t3`. T3 state lives in `.t3/`;
  Pi authentication, settings and native sessions in `.pi/agent/`.
- `/mnt/SSD/apps/t3code/tmp` mounts at `/tmp`, including scratch `/tmp/opencode`.
  The directory is disk-backed and cleared before every container start.
- `/mnt/SSD/apps/t3code/nix-root/nix` mounts at `/nix` as its private store.
- `/mnt/SSD/apps/workspaces` mounts at `/workspace` in T3 Code. Syncthing
  retains the same in-container folder paths.
- `/mnt/SSD/agent-config` mounts read-write at `/agent-config` in T3 Code. It contains `AGENTS.md` and `skills/`. Direnv trust is machine-local and defined in Nix.
  Syncthing mounts the same directory at `/var/syncthing/Sync/agent-config`,
  with the same UID and without recursively changing its permissions.

The image root is read-only, capabilities are dropped and no-new-privileges
is enabled. Limits are 8 GiB RAM, four CPUs and 2048 PIDs. Nix sandboxing stays
deliberately disabled. Approval modes and project trust are not OS sandboxes.
No host daemon/runtime socket is mounted. Workspace and instruction files
remain shared with Syncthing.

Cache configuration is baked into that read-only root at `/etc/nix/nix.conf`
from `flake/caches.nix` with `cudaSupport = true`: every shared substituter plus
`cache.nixos-cuda.org`, so the container can build `computerone`'s CUDA
configuration. Edit the cache lists in `flake/caches.nix` and redeploy; no
per-user Nix configuration is needed inside the container.

Chromium with fonts/container-compatible flags, nvim-fmt, Nix, nix-direnv,
Git/GitHub CLI, SSH and the existing agent utilities are available. Language
formatters still come from project devShells. `agent-browser` is installed as a
CLI, and its version-matched skill is published alongside the filtered skills.
Its wrapper selects the same Nix Chromium,
with standard Fontconfig aliases, DejaVu and Liberation fonts, Noto script and
CJK fallbacks, color emoji, `--no-sandbox` and `--disable-dev-shm-usage`.
No MCP server, npm install, browser download or `install --with-deps` is needed.
Run `agent-browser skills get core` for usage, then use `agent-browser open`,
`snapshot` and `close`. Browser sessions/state remain in the writable home/tmp;
no dashboard or browser port is exposed. Recreate the container after deployment
and reload existing Pi sessions to discover the skill.

The bot SSH secret is read-only and rotation restarts T3 Code. Its legacy
`openchamber-ssh-key` secret name and `public_keys/ssh/openchamber.pub` grants
remain in use so the existing agent identity keeps working. The daily
`t3code-nix-gc` timer uses non-destructive `nh clean user`, preserving live
direnv roots. Runtime/extensions are private-store seed roots. Do not wipe the store
to upgrade.

## Shared instructions and skills

The T3 publisher links `/agent-config/AGENTS.md` into all five provider profiles
as their global instructions. See the [fleet guide](T3CODE_FLEET.md) for the
profile filenames. Skills get separate views based on `harness` and `machine`
frontmatter. The skill library is not itself a discovery root.

The host directory has UID 5021/containers ownership and an inherited admin
ACL. Host edits and edits through T3 Code affect the same source.
Directory mounts keep atomic editor/future Syncthing replacements visible.
Send `/t3-reload` in an idle Pi thread to refresh resources.

The directory is available to the Syncthing container at `/var/syncthing/Sync/agent-config`.
The mount does not configure synchronization. Never sync provider state,
credentials, sessions, generated views, or migration backups with `agent-config`.

## Declarative extensions and direnv

Startup removes old generated `~/.agents/skills` aliases into `/agent-config/skills`
and the direct shared path in Pi's settings. Unrelated paths and existing backups
are preserved. After deploying, use `/t3-reload` or reopen existing Pi threads.

`services/pi/extensions/default.nix` pins reviewed sources/hashes. Local store
paths load without npm/Git downloads at startup. `setup.py` reconciles only
Nix-owned resource entries; custom extensions, model settings and credentials
remain writable. Installed extensions are:

- Workspace integration: direnv for agent bash and Pi `!`/`!!` commands, plus
  scoped Pi project trust.
- `@juicesharp/rpiv-ask-user-question`, including required `rpiv-config` but
  not the umbrella workflow/optional i18n extension. T3 uses sequential native
  RPC dialogs, textual multi-select and custom answers, not terminal tabs/notes.
- `pi-t3code-reload`: `/t3-reload` refreshes extensions, skills, context files,
  prompts, themes and settings without a model request or lost history. It
  refuses busy/queued/reentrant reloads. Restart the session if reload fails
  after runtime shutdown or hangs. Reload does not upgrade the Pi executable.
  Pi does not count a standalone RPC bash command as busy, so avoid reloading
  while such a command is running.
- `pi-free-provider` 0.2.5: adds the Cline Free and OpenCode Zen Free model
  providers. Bun is installed for its loopback-only Zen relay; no extra
  container port is published. Sign in through `/clinefree` or `/zenfree`
  in Pi's terminal UI inside the container, since the extension's custom menus
  are not supported by T3's RPC UI. Credentials and metadata caches stay in
  `/home/t3/.pi/agent`, outside agent-config and Syncthing. Models/metadata
  refresh from upstream after authentication; the extension code itself stays
  pinned in Nix. Existing model preferences are not changed.

Update pinned sources/dependencies in Nix, check, rebuild and deploy. Recreate
the container to reconcile changed extension paths, then reload existing Pi
threads. Restart sessions after changing Pi itself. Do not use `pi update` to
replace the Nix-managed executable or put extension code in agent-config.

Direnv automatically approves `.envrc` files below `/workspace/` and
`/home/t3/.t3/worktrees/`. A wrapper selects the Nix-generated whitelist only
when both the directory and `.envrc` pass lexical and resolved path checks.
Sibling-prefix paths, `.envrc` files at either trust root itself,
and symlink escapes retain manual approval. Changes from Git pulls are trusted
automatically in approved roots. Both scopes use nix-direnv and strict
environment evaluation, so failed setup does not fall through into command
execution. Pi project settings/extensions have a separate trust policy.

Each Pi bash call runs `direnv exec` at its execution cwd. Changes/unsets stay
in the child process; native Pi streaming, cancellation and timeouts remain.
Setup output is shown only if direnv fails (including cancellation or timeout
during setup), never because the command fails. Command stdout/stderr always
stream normally.
A blocked/failed `.envrc` prevents command execution. Project-cwd changes
between calls select the new environment. A `cd` **inside one command** does
not run an interactive prompt hook: use `direnv exec /path/to/project bash -c
'command'` explicitly. T3's interactive Bash loads direnv at each prompt.

### Shell direnv plugins

The Nix-managed T3 server and desktop launcher install and enable
`direnv@billy-local` in the provider's Codex profile at startup. They install
from the Nix store using Codex's plugin installer. Review and trust the plugin
hook using `/hooks` in the Codex CLI under the
[same profile as T3](T3CODE_FLEET.md), then start a fresh T3 Codex session.

The Nix-managed T3 Claude Code binary loads its direnv plugin via
`--plugin-dir`. The Nix-managed Antigravity binary installs and enables its
plugin in the `--gemini-dir` profile when T3 launches ACP.
Use the provider binary paths and profile
settings documented in the [fleet setup](T3CODE_FLEET.md).

These hooks load direnv inside local shell tool calls, using each command's
execution directory and the existing direnv wrapper on PATH. If direnv rejects
the environment, the shell shows the setup diagnostics and exits before running
the requested command. Successful setup runs quietly.
An in-command `cd` keeps the environment loaded at startup. The setup preamble
can affect exact command-prefix approvals.

## Compatibility and acceptance

Copied skills/instructions are intentionally unchanged:

- OpenChamber browser, rendering, notifications, knowledge, schedules and
  session tools do not become Pi tools. Use the `agent-browser` CLI/skill for
  shell-driven browser automation instead.
- `define-plan` references subagents and questions. The requested extension
  supplies `ask_user_question`, but no Pi subagent extension is added.
- OpenCode/OpenChamber built-in skills and injected harness instructions are
  not files in the migrated trees and are not cloned. OpenCode skill policies
  are not translated into Pi policy.
- Shell-oriented skills retain searxng, read-nix-docs, agent-up, Byparr and
  Python/PDF utilities. Some still require npx, project dependencies, remote
  access or a running service.
- Global instructions retain original OpenCode wording/paths. `/tmp/opencode`
  remains available; the nix-store guard and other tool ports are deferred.

Monitoring uses `/.well-known/t3/environment`, not a nonexistent `/health`
that might return SPA HTML. The framework checks status, not the JSON body.
After deployment/authentication verify a real Pi thread, model discovery,
direnv commands, formatting, skills, both extension UIs, resume after restart,
shared edits, terminal integration, pairing and rejection of unauthenticated
protected operations.

See [the snapshot guide](SERVERONE_SNAPSHOTS.md) for the workspace cutover.
