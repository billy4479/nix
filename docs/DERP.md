# DERP / STUN architecture

Region `999` (`polpetta` / `derp.polpetta.online`) runs directly on `vps-proxy` ([`derper-derp.nix`](../system/hosts/vps-proxy/derper-derp.nix), [`derper-stun.nix`](../system/hosts/vps-proxy/derper-stun.nix), [`sni-demux.nix`](../system/hosts/vps-proxy/sni-demux.nix)); Headscale on `serverone` disables its embedded DERP (`server-policy` asserts this) and advertises [`derp-custom.yaml`](../services/services/headscale/derp-custom.yaml). `derp.polpetta.online` must stay a DNS-only record (not Cloudflare-proxied).

## Non-obvious wiring

- **PROXY protocol on `:443`:** `sni-demux.nix` terminates no TLS and writes PROXY protocol v1 so `serverone` nginx (`:4443`) sees real client IPs. Because `derper` cannot parse PROXY protocol, the `derp.polpetta.online` branch strips it through a loopback hop before reaching `127.0.0.1:8443`.
- **Admission (`/verify`):** `derper-derp` POSTs connecting node keys to `https://headscale.polpetta.online/verify` (fail-open by default so a temporary Headscale outage does not break relaying).
- **Dedicated TLS cert:** `serverone` issues a separate `derp.polpetta.online` lineage (never sends the web wildcard key to `vps-proxy`) and pushes a validated JSON bundle over restricted SSH (`derp-certificates`). On `vps-proxy`, the installer runs before `derper-derp` and restarts it asynchronously with `--no-block try-restart` to avoid a systemd deadlock (tested by `checks.x86_64-linux.derp-certificates` and `server-policy`).

## Testing and operator commands

`derper`'s STUN listener only answers Tailscale-format STUN probes (`SOFTWARE="tailnode"` + `FINGERPRINT`); generic RFC 5389 clients time out by design.

```sh
# Probe DERP via the :443 SNI demuxer
curl -fsS https://derp.polpetta.online/derp/probe
curl -o /dev/null -w '%{http_code}\n' https://derp.polpetta.online/generate_204

# Verify DERP-only cert (not wildcard)
openssl s_client -connect derp.polpetta.online:443 -servername derp.polpetta.online </dev/null

# Force an immediate cert renewal + push to vps-proxy (on serverone)
sudo systemctl start certbot-renew.service
```
