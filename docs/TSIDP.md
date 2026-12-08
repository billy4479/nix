# `tsidp` (OIDC identity provider)

`tsidp` ([`services/services/tsidp.nix`](../services/services/tsidp.nix), patched in [`packages/tsidp/`](../packages/tsidp/)) authenticates tailnet users via Tailscale WhoIs at `https://idp.polpetta.online`. Relying parties are listed in `tsidp.nix`'s `web.allowedSources`.

## Non-obvious invariants

- **Email local part == Headscale username (operator-enforced):** every Headscale user's Email must be `<username>@mail.polpetta.online` (unroutable by design), set **at user creation before first login** and **never renamed**. `tsidp` derives `username`/`preferred_username` from the email local part; renaming orphans accounts in OpenCloud and username-keyed RPs.
- **Real tailnet IPs:** `serverone` runs Tailscale with `--snat-subnet-routes=false` (checked by `server-policy`) so nginx forwards real `100.64.0.0/10` addresses via `X-Real-IP` to `tsidp` (`-trusted-proxy 10.0.1.6`).
- **Preauth key tags:** Headscale >= 0.29 rejects `-advertise-tags` combined with a preauth key (checked by `server-policy`). Bake `tag:idp` into the preauth key instead.
- **Headscale policy & OIDC:** edit [`services/services/headscale/policy.nix`](../services/services/headscale/policy.nix) in Git (never Headplane) and keep `tag:idp` `tagOwners` and `tailscale.com/cap/tsidp` grants (`extraClaims`, `allow_admin_ui`, `allow_dcr`). Headscale's own `oidc:` block stays disabled (checked by `server-policy`).
- **Opaque access tokens & in-memory sessions:** access tokens are opaque (not JWTs), so RPs must read claims from `/userinfo` or the ID token. Restarting `tsidp` drops active sessions.

## Operator commands

```sh
# Create a tagged preauth key for tsidp (disables node key expiry)
sudo exec-in-container headscale headscale preauthkeys create \
  --user 1 --reusable --expiration 90d --tags tag:idp
```

Common OIDC endpoints: issuer `https://idp.polpetta.online`, paths `/authorize`, `/token`, `/userinfo`, scopes `openid profile email`.
