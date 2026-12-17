# Attic Binary Cache (`attic.polpetta.online`)

Self-hosted Nix binary cache running on `serverone` via [`services/services/attic.nix`](../services/services/attic.nix).

## Overview

- **Endpoint:** `https://attic.polpetta.online` (cache name `main`), `access = "tailnet"` (LAN + Tailscale only).
- **Storage & DB:** Metadata lives in the shared `postgresql` container (`ssd_pool`, `attic` database), while local NAR chunks (1 MiB average chunk size) are stored under `/mnt/HDD/apps/attic/storage` (`hdd_pool/apps/attic`), with automatic Attic garbage collection keeping paths for `3 months`.
- **Pulling:** The `main` cache is public inside the tailnet, so clients do not need a `netrc-file` to substitute from it. [`flake/caches.nix`](../flake/caches.nix) gates the cache behind `includeLocalCache` so GitHub Actions and `vps-proxy` never try to reach it.
- **Pushing:** [`system/modules/attic-push.nix`](../system/modules/attic-push.nix) configures a non-blocking `post-build-hook` on `computerone`, `portatilo`, and `serverone`. Builds append `$OUT_PATHS` to `/var/lib/attic-push/queue`; `attic-push.service` (triggered by `attic-push.path` and retried every 15 minutes by `attic-push.timer`) uploads them asynchronously via `attic push --no-closure` so only locally built outputs are uploaded without re-uploading upstream-cached dependencies. Offline builds do not block and retry automatically when `serverone` is reachable again.
- **Interactive CLI on `serverone`:** [`user/modules/applications/attic.nix`](../user/modules/applications/attic.nix) installs `attic-client` and renders `~/.config/attic/config.toml` from the `attic/push-token` sops secret for `billy`, so manual `attic push main <path>` commands work directly on `serverone`.
- **`t3code` container:** Because `t3code` uses `hostNixDaemon = true`, builds run through `serverone`'s host `nix-daemon` and automatically pull from and push to Attic. In addition, [`services/services/t3code.nix`](../services/services/t3code.nix) includes `attic-client` on `PATH` and mounts a pre-authenticated `~/.config/attic/config.toml` once `polpetta.atticPush.enable` is active, so manual `attic push main <path>` commands work directly inside the container.

## Populating the cache

To build every package in this flake (and queue its closure for Attic upload):

```sh
nix build --no-link .#all-packages
```

To do the same for all NixOS and Home Manager configurations:

```sh
nix build --no-link .#all-systems
```

If `.#all-packages` is already present in the local Nix store (so `post-build-hook` does not fire again), push its closure explicitly:

```sh
attic push main "$(nix build --no-link --print-out-paths .#all-packages)"
```

## One-time bootstrap

1. **Generate the RS256 JWT signing secret** and a PostgreSQL password, and add them to `serverone.yaml` in `nix-secrets` under `attic.token-rs256-secret` and `attic.db-password`:

   ```sh
   openssl genrsa -traditional 4096 | base64 -w0
   openssl rand -hex 32
   ```

   Then create the `attic` role and database in the shared PostgreSQL container on `serverone`:

   ```sh
   sudo exec-in-container postgresql /bin/psql -U postgres -c \
     "CREATE ROLE attic WITH LOGIN PASSWORD '<DB_PASSWORD>';"
   sudo exec-in-container postgresql /bin/psql -U postgres -c \
     "CREATE DATABASE attic OWNER attic;"
   ```

2. **Deploy `serverone`** (`stage-serverone --activate`). While `localCachePublicKey` is `null` in [`flake/caches.nix`](../flake/caches.nix), the server starts cleanly without activating client pulls or pushes yet.

3. **Mint an admin token and a shared fleet push token** on `serverone`:

   ```sh
   # Temporary admin token for creating the cache
   sudo exec-in-container attic atticadm -f /etc/attic/server.toml make-token \
     --sub admin --validity "1h" \
     --pull "*" --push "*" --create-cache "*" --configure-cache "*" --configure-cache-retention "*"

   # Long-lived push token shared by computerone, portatilo, and serverone
   sudo exec-in-container attic atticadm -f /etc/attic/server.toml make-token \
     --sub fleet-push --validity "10y" \
     --pull "main" --push "main"
   ```

4. **Create and configure the `main` cache** (using the temporary admin token from step 3), register upstream cache signing key names so manual `attic push` skips paths already cached upstream, and inspect its public key:

   ```sh
   nix shell nixpkgs#attic-client
   attic login polpetta https://attic.polpetta.online <ADMIN_TOKEN>
   attic cache create main --public
   attic cache configure main \
     --upstream-cache-key-name cache.nixos.org-1 \
     --upstream-cache-key-name nix-community.cachix.org-1 \
     --upstream-cache-key-name catppuccin.cachix.org-1 \
     --upstream-cache-key-name noctalia.cachix.org-1 \
     --upstream-cache-key-name cache.nixos-cuda.org \
     --upstream-cache-key-name cache.flakehub.com-3
   attic cache info main
   ```

5. **Activate fleet pulling and pushing:**
   - Add the `fleet-push` token from step 3 to `serverone.yaml`, `computerone.yaml`, and `portatilo.yaml` in `nix-secrets` under `attic.push-token`.
   - Set `localCachePublicKey` in [`flake/caches.nix`](../flake/caches.nix) to the `Public Key` printed by `attic cache info main` (e.g. `"main:..."`).
   - Deploy `serverone`, `computerone`, and `portatilo`.
