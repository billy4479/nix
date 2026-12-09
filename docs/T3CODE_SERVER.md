# T3 Code on `serverone`

Runs at `https://t3code.polpetta.online` (`admin-only`, container defined in [`services/services/t3code.nix`](../services/services/t3code.nix), extensions pinned in [`services/pi/extensions/default.nix`](../services/pi/extensions/default.nix), fleet setup in [`T3CODE_FLEET.md`](T3CODE_FLEET.md)).

## Non-obvious design notes

- **Shared UID & storage:** shares UID `5021` / GID `5000` with Syncthing so workspace (`/workspace`) and `/agent-config` edits do not break permissions.
- **Extensions & updates:** pin Pi extensions in `services/pi/extensions/default.nix`; never run `pi update` or put extension code in `/agent-config`. After deploying extension changes, send `/t3-reload` in an idle Pi thread (restart sessions after upgrading Pi itself).
- **Host Nix daemon:** uses `hostNixDaemon = true` (`NIX_REMOTE=daemon`), sharing the host `/nix/store` (read-only) and `/etc/nix/nix.conf` with builds bounded by host `nix-daemon.service` limits and cleaned by host `nh clean`.
- **Direnv trust:** auto-approves `.envrc` strictly below `/workspace/` and `/home/t3/.t3/worktrees/` (excluding the roots themselves and symlink escapes). Inside one shell command, `cd` does not trigger a prompt hook; use `direnv exec /path bash -c '...'`.
- **Browser automation:** `agent-browser` uses the container's Nix Chromium (`--no-sandbox`, `--disable-dev-shm-usage`); no MCP server or npm install needed.
- **Secrets hygiene:** never sync provider state, credentials, sessions, generated views, or pairing links via `/agent-config` / Syncthing.

## Operator commands (on `serverone`)

```sh
# Interactive TTY for Pi /login or provider sign-in (exec-in-container has no TTY)
sudo nsenter --target "$(systemctl show -p MainPID --value t3code.service)" \
  --mount --net --ipc --uts --setuid 5021 --setgid 5000 -- env HOME=/home/t3 /bin/pi

# Create a native pairing link (treat output as a password)
sudo exec-in-container t3code t3 auth pairing create \
  --base-dir /home/t3/.t3 --base-url https://t3code.polpetta.online
```
