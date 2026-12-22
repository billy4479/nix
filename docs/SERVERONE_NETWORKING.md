# serverone firewall and routing

The nftables ruleset has several owners. Do not use `nft flush ruleset`:

| Owner | Rules |
| --- | --- |
| `nftables.service` | NixOS host input and reverse-path filtering, forwarding, `inet container-portmap` DNAT/hairpin for published ports, `inet serverone-routing` conntrack marks and source NAT |
| `tailscaled` | Native nftables input/forwarding, anti-spoofing and Tailscale marks. Subnet-route SNAT stays disabled |
| `polpetta-raw-firewall.service` | `inet` and `bridge` `polpetta_raw` tables; endpoint ACLs apply after DNAT and also to bridge peers, and `container_egress` enforces default-deny routed container egress |
| `qbittorrent-egress.service` | `ip qbittorrent_egress` uplink guard and qBittorrent source-policy route in VPS mode. See [switching egress](QBITTORRENT-EGRESS.md). |

NixOS still uses existing host port/interface declarations. It also trusts
`tailscale0` for host input, since an accept in Tailscale's separate base chain
cannot override the host firewall. Forwarding permits established/related traffic,
DNAT, LAN and WireGuard access to the `containers0` bridge, bridge egress, and
Tailscale routing. Unrelated new forwarding outside those paths is not allowed.
The independent raw endpoint drops, default-deny container egress, and torrent
kill switch still take precedence.

Routed container egress (`containers0` -> `enp2s0`, `wg0`, or `tailscale0`) is
default-deny in `inet polpetta_raw` (`chain container_egress`). Containers must
opt in via `egress.internet = true` (non-RFC1918/CGNAT/link-local destinations
on `enp2s0`/`wg0`) or `egress.tailnet = true` (`tailscale0`). Initiating
outbound connections from containers to LAN hosts is always blocked. Replies to
inbound traffic (`ct state established,related`) and same-bridge traffic remain
unaffected. Dropped egress packets are rate-limited logged to the kernel journal
with prefix `polpetta-egress-drop: `.

Container source NAT is in the host-owned `serverone-routing` chain:
qBittorrent's WireGuard exception must be in the same chain as the general bridge
masquerade. Tailscale traffic leaving `enp2s0` is masqueraded for exit-node use
(IPv4 and IPv6); traffic to container IPs keeps the original tailnet source.
WireGuard return flows restore conntrack bit `0x1` on the bridge ingress without
replacing other mark bits. The vps-proxy configuration is unchanged.

Host port publications (`ports` in `polpetta.containers`) are rendered into the
declarative `inet container-portmap` nftables table (external + localhost DNAT
and hairpin masquerading).

## Cutover and rollback notes

Build and stage the desired generation, then use a maintenance reboot with
console access when cutting over from `nerdctl0` + CNI to `containers0` +
declarative nftables DNAT. A live firewall reload does not migrate existing
conntrack entries, old CNI rules, or running container network sandboxes. Do not
try to fix this by flushing all firewall tables: a reboot clears old in-kernel
state and lets each service install its own rules again.

After boot, inspect `nft list ruleset`, `ip rule`, `ip route show table 51820`,
and `systemctl list-units --all 'netns-*'` and `systemctl list-dependencies all-containers.target`. Check LAN and tailnet name
resolution and ingress, a published TCP and UDP port, tailnet subnet and
IPv4/IPv6 exit-node connectivity, public edge return traffic, and that
qBittorrent in VPS mode cannot fall back to the LAN when WireGuard is unavailable.
