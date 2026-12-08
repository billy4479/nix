# Agent previews (`agent-preview`)

`agent-preview` temporarily exposes a loopback app inside the T3 Code container to Headscale `group:admin` devices on `10.0.2.6` (HTTPS/WebSockets via dedicated nginx listener + relay, or native TCP/UDP on ports `20000-20063`). Share the returned endpoint, never the management token (`AGENT_PREVIEW_TOKEN`).

```sh
agent-preview request --tcp 20042 --web  # HTTPS and WebSockets
agent-preview request --tcp 20043        # native TCP
agent-preview request --udp 20044        # native UDP
```

- Leases last 30 minutes (renewable); release, expiry, or restart closes access, not the app.
- Browser previews share the `polpetta.online` site; only open previews you trust.

## Certificate provisioning (before first enable on `serverone`)

```sh
sudo exec-in-container certbot certbot certonly \
  --non-interactive --agree-tos --register-unsafely-without-email \
  --cert-name agent-preview.polpetta.online \
  --dns-cloudflare --dns-cloudflare-credentials /cloudflare.ini \
  --dns-cloudflare-propagation-seconds 60 \
  -d '*.preview.internal.polpetta.online' -d '*.preview.polpetta.online'
```
