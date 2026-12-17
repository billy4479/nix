# Containers (`serverone`)

User-facing services are defined via `polpetta.services` ([`SERVICES.md`](SERVICES.md)). `containers/` holds only infrastructure containers (`module.nix`, `container-run`, `exec-in-container`, `nginx`, `certbot`). Option schemas and defaults live in [`containers/container-options.nix`](../containers/container-options.nix); invariants are enforced by `assertions` in [`containers/module.nix`](../containers/module.nix).

## Conventions and rationale

- **Runtime:** Native hardened systemd units (`<name>.service` in `all-containers.slice`) launched by [`containers/container-run`](../containers/container-run/default.nix) inside each unit's private mount namespace and network namespace (`netns-<name>.service`). No `containerd`, `nix-snapshotter`, `nerdctl`, or CNI daemon is used.
- **Privilege-boundary tooling:** High-risk host components that cross or manage container namespaces (`container-run`, `exec-in-container`, `agent-exec`) are written in Rust with zero external crate dependencies to keep the TCB small, auditable, and memory-safe.
- **IPs and IDs:** `10.0.1.<id>` (`id` in `2..255`) attached to the host `containers0` bridge (`10.0.1.1/24`). IDs `2..127` are used for DNS-exposed containers, `128..255` for internal/plumbing containers. ID `131` (`10.0.1.131`) stays reserved for the retired frp compatibility entry.
- **Rootfs and `/nix/store`:** Each service starts from a `buildEnv` root ([`image-root.nix`](../containers/image-root.nix)) mounted as a read-only `overlayfs` (always remounted read-only after setup). By default, only the service's own `closureInfo` paths are bind-mounted read-only into `/nix/store`. Prefer referencing the executable directly in `entrypoint` over copying it into `copyToRoot`; keep `copyToRoot` for tools needed on `PATH` (e.g. `certbot`, `psql`) or fixed filesystem layouts. `/bin/sh`, CA certs, coreutils, and `/etc/{passwd,group,nsswitch.conf,hosts}` are included automatically.
- **Privileges & limits:** All capabilities are dropped and `no-new-privileges` is enabled by default, and every container runs with a read-only rootfs. Use the dedicated module options (`capabilities`, `memory`, `cpus`, `pidsLimit`, `nofileLimit`, `shmSize`, `devices`, `netSysctls`, `tmpfs`). `/tmp` defaults to a 128MB tmpfs (counts toward `memory`); raise it when an app buffers large files (e.g. nginx `proxy_temp_path`).
- **Startup ordering:** `polpetta-raw-firewall -> bind9 -> nginx -> headscale -> other containers` (inferred from `dns`, `useNginx`, and `dependsOn`). ZFS mount guards in [`data-mounts.nix`](../system/hosts/serverone/data-mounts.nix) run in host-mount-namespace `data-mounts-<name>.service` units before container start; if a guard fails, check `zfs list -o name,mountpoint,mounted`.
- **Host Nix daemon (`t3code`):** `t3code` sets `hostNixDaemon = true`, mounting host `/nix/store` read-only and `/nix/var/nix/daemon-socket` as an untrusted `nix-daemon` user (`NIX_REMOTE=daemon`). Host `nix-daemon.service` is capped at `MemoryHigh=8G`, `MemoryMax=10G`, `CPUQuota=400%`.

## Inspection commands

```sh
# Live container ID / IP / access / domain / resource override table
cat "$(nix build --no-link --print-out-paths .#container-map)"

# Inspect the rendered, nginx -t validated nginx config
nix build .#nginx-config && cat result/nginx.conf result/vhosts.conf

# Run a command inside a running container on serverone (requires sudo password; supports interactive TTYs)
sudo exec-in-container <name> <command> [args...]

# From inside t3code, agents use the Telegram-approved broker (no sudo/SSH):
agent-exec --reason "why" <name> <command> [args...]

# View container logs on serverone
journalctl -u <name>.service
```

## Approval broker (`telegram-gate` & `agent-exec`)

- `telegram-gate.service` ([`telegram-gate.nix`](../system/hosts/serverone/telegram-gate.nix)) runs unprivileged on `serverone` as the sole `getUpdates` poller for `telegram-bot/token`, exposing isolated per-client Unix sockets for `wa-reader` (`/run/telegram-gate/wa-reader/gate.sock`) and `agent-exec` (`/run/telegram-gate/agent-exec/gate.sock`).
- `agent-exec.service` ([`agent-exec.nix`](../system/hosts/serverone/agent-exec.nix)) exposes `/run/agent-exec/control.sock` into `t3code` and gates container execution behind per-container Telegram approval (`Approve once`, `Approve 5m`, `Approve 15m`, `Deny`, plus `Revoke` to terminate in-flight commands immediately).
