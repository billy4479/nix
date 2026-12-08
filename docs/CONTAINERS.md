# Containers (`serverone`)

User-facing services are defined via `polpetta.services` ([`SERVICES.md`](SERVICES.md)). `containers/` holds only infrastructure containers (`module.nix`, `nginx`, `certbot`). Option schemas and defaults live in [`containers/container-options.nix`](../containers/container-options.nix); invariants are enforced by `assertions` in [`containers/module.nix`](../containers/module.nix).

## Conventions and rationale

- **IPs and IDs:** `10.0.1.<id>` (`id` in `2..255`). IDs `2..127` are used for DNS-exposed containers, `128..255` for internal/plumbing containers. ID `131` (`10.0.1.131`) stays reserved for the retired frp compatibility entry.
- **Images:** built locally with `nix-snapshotter.buildImage` (no upstream pulls). Prefer referencing the executable directly in `entrypoint` over copying it into `copyToRoot`; keep `copyToRoot` for tools needed on `PATH` (e.g. `certbot`, `psql`) or fixed filesystem layouts. `tini --`, `/bin/sh`, CA certs, coreutils, and `/etc/{passwd,group,nsswitch.conf}` are included automatically.
- **Privileges & limits:** all capabilities are dropped and `no-new-privileges` is enabled by default. Use the dedicated module options (`capabilities`, `readOnlyRootfs`, `memory`, `cpus`, `tmpfs`); managed flags are rejected in `extraOptions`. `/tmp` defaults to a 128MB tmpfs (counts toward `memory`); raise it when an app buffers large files (e.g. nginx `proxy_temp_path`).
- **Startup ordering:** `bind9 -> nginx -> headscale -> other containers` (inferred from `dns`, `useNginx`, and `dependsOn`). ZFS mount guards in [`data-mounts.nix`](../system/hosts/serverone/data-mounts.nix) run before container start; if a guard fails, check `zfs list -o name,mountpoint,mounted`.
- **Private Nix stores:** T3 Code runs daily non-destructive `nh clean user` inside its container (host GC cannot clean it). Never enable `privateNixStore.wipeAboveGib` routinely on a live dev container.

## Inspection commands

```sh
# Live container ID / IP / access / domain / resource override table
cat "$(nix build --no-link --print-out-paths .#container-map)"

# Build one container image
nix build .#nixosConfigurations.serverone.config.system.build.containerImages.<name>

# Inspect the rendered, nginx -t validated nginx config
nix build .#nginx-config && cat result/nginx.conf result/vhosts.conf
```
