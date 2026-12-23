# Syncthing over Tailscale

Syncthing runs in a hub-and-spoke topology centered on `serverone` (`10.0.1.2`), reachable only over Tailscale (`100.64.0.0/10`). Global discovery, local discovery, NAT traversal, relays, and STUN are disabled on all managed nodes, and the `syncthing` container has `egress.tailnet = true` with no internet egress.

## Transport & Addressing

- **Hub (`serverone`):** Container IP `10.0.1.2` (advertised via Tailscale subnet route `10.0.1.0/24`). No host ports are published on `serverone`.
- **Desktop/laptop clients (`computerone`, `portatilo`):** Declaratively configured in [`user/modules/services/syncthing.nix`](../user/modules/services/syncthing.nix) to listen on `quic://0.0.0.0:22000` and connect exclusively to `quic://10.0.1.2:22000`. [`system/modules/extra-network.nix`](../system/modules/extra-network.nix) allows UDP `22000` on `tailscale0`.
- **Android (`pixel-10a`, BasicSync):** Currently uses `tcp://10.0.1.2:22000` as a workaround for QUIC over Android's Tailscale `VpnService` TUN (see below). `serverone`'s raw firewall restricts `22000/tcp` strictly to `100.64.0.1/32`.

## Networking Findings (QUIC over Tailscale from a Container)

Getting QUIC (`quic-go`) working cleanly between a Linux container (`10.0.1.2`) and Tailscale peers (`100.64.0.0/10`) required three specific fixes on `serverone`:

1. **Container `eth0` MTU must be `1280` ([`services/services/syncthing.nix`](../services/services/syncthing.nix), [`containers/module.nix`](../containers/module.nix)):**
   - `quic-go` starts with $1280\text{ B}$ UDP payloads ($1308\text{ B}$ IPv4) and sets `IP_PMTUDISC_PROBE` (`DF=1`) on Linux.
   - `IP_PMTUDISC_PROBE` ignores route MTU (`ip route ... mtu lock 1280`) and only checks the interface MTU (`eth0`). With `eth0` at $1500\text{ B}$, `sendmsg()` succeeded locally and `serverone` dropped every packet forwarding onto `tailscale0` (MTU $1280\text{ B}$, incrementing `Ip.FragFails`).
   - Setting `mtu = 1280` on `syncthing`'s `eth0` makes `sendmsg()` return `EMSGSIZE` immediately so `quic-go` falls back to $1200\text{ B}$ UDP payloads ($1228\text{ B}$ IPv4 $\le 1280\text{ B}$).
   - All containers also get `ip route add 100.64.0.0/10 via 10.0.1.1 mtu lock 1280` for non-`IP_PMTUDISC_PROBE` traffic.

2. **Disable `tailscaled` TUN UDP GRO ([`system/hosts/serverone/default.nix`](../system/hosts/serverone/default.nix)):**
   - With TUN UDP GRO enabled, `tailscaled` coalesced back-to-back ~770 B QUIC handshake packets into $1546\text{–}1570\text{ B}$ UDP skbs on `tailscale0`, which stalled QUIC handshakes when forwarded into the container.
   - Setting `TS_TUN_DISABLE_UDP_GRO = "true"` keeps incoming UDP packets uncoalesced within the $1280\text{ B}$ MTU.

3. **Skip bridge masquerade for `10.0.1.0/24` exiting `tailscale0` ([`system/hosts/serverone/firewall.nix`](../system/hosts/serverone/firewall.nix)):**
   - Tailnet peers route `10.0.1.0/24` directly via `serverone` (`--snat-subnet-routes=false`).
   - Skipping masquerade for `ip saddr 10.0.1.0/24 oifname "tailscale0"` preserves real container source IPs and avoids symmetric UDP `22000 <-> 22000` conntrack collisions.

## Known Issue: QUIC over Android Tailscale (`pixel-10a`)

- Tested with both SyncUP (`v1.1.16`) and BasicSync (`v3.30`, Syncthing `v2.1.7`, `quic-go v0.63.0`): both hit `no recent network activity` when dialing `quic://10.0.1.2:22000` over Android's Tailscale `VpnService` TUN (`tun1`, MTU $1280\text{ B}$).
- Packet captures on `tailscale0` showed `pixel-10a` transmitting single-packet $69\text{ B}$ `Initial` ACKs and $787\text{–}900\text{ B}$ `Handshake` packets (and raw $1252\text{ B}$ UDP / ICMP with `DF=1` also passed), while larger / multi-packet `UDP_SEGMENT` (GSO) or OOB-ancillary QUIC `Initial` (`ClientHello`/`ServerHello`) sends never left `pixel-10a` through `tun1`.
- **Workaround:** `pixel-10a` (BasicSync) connects to `serverone` via `tcp://10.0.1.2:22000` while `computerone` and `portatilo` stay QUIC-only. Once QUIC over Android Tailscale TUN works reliably (e.g., after upgrading BasicSync to `v3.35+` / future `quic-go` or Tailscale Android fixes), remove the `22000/tcp` rule from [`services/services/syncthing.nix`](../services/services/syncthing.nix), remove `tcp://0.0.0.0:22000` from `serverone`'s listen addresses, and switch `pixel-10a` back to `quic://`.
