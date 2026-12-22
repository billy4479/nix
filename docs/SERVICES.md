# `polpetta.services`

One file per service under [`services/services/`](../services/services/) declares its container (`container`), optional HTTP endpoint (`web`), and optional raw TCP/UDP ports (`raw`). From that declaration, [`services/module.nix`](../services/module.nix) generates nginx vhosts, `vps-proxy` WireGuard DNAT forwards, `polpetta-raw-firewall.service` nftables rules, bind9 records, and blackbox probes.

Option schemas, types, and assertions live in [`services/module.nix`](../services/module.nix) and are checked by `checks.x86_64-linux.server-policy`.

## Access tiers

| Tier | Reachable from | Applies to |
| --- | --- | --- |
| `local` | LAN only (RFC1918) | `web`, `raw` |
| `tailnet` | LAN + tailnet (`100.64.0.0/10`) | `web`, `raw` |
| `tailnet-only` | Tailnet only (+ explicit `allowedSources`) | `web` |
| `public` | Internet via `vps-proxy` | `web`, `raw` |
| `admin-only` | Headscale `group:admin` over `tailscale0` on dedicated IP `10.0.2.6:443` | `web` |

- Default-deny nftables hooks (`polpetta-raw-firewall.service`) block unsolicited routed and same-bridge traffic to service container IPs unless matched by a declared `raw` port, nginx -> `web.port`, or `web.integrationClients`.
- Routed container egress is also default-deny in `polpetta-raw-firewall.service`: containers cannot initiate outbound connections to the internet, tailnet, or LAN unless opted in with `container.egress.internet = true` or `container.egress.tailnet = true` (LAN initiation is always blocked; drops log as `polpetta-egress-drop: `).
- Canonical web domains default to `<name>.polpetta.online` (single-label hosts under `polpetta.online`). Static sites (`polpetta.online` apex, `qr.polpetta.online`) live under `sites/` and are wired directly in nginx.
- Both `serverone` and `vps-proxy` import `services/services/`, so host-specific options (sops secrets, sysctls, firewall) in service files must be gated with `lib.mkIf ((options.polpetta or { }) ? containers)`.
