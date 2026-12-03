# Preshared key rollout for the public edge tunnel

The `wg0` tunnel connects `vps-proxy` and `serverone`. It carries public
forwarding to serverone and return traffic for policy-routed services.
WireGuard can mix a random 32-byte preshared key into its handshake. This
adds protection against future decryption of recorded sessions as long as
the shared key stays secret. This rollout covers the dedicated edge tunnel.
[WireGuard protocol](https://www.wireguard.com/protocol/)

## Prepare

1. Choose a short maintenance window. Expect public services that traverse
   `wg0` to be briefly unreachable while the peers switch. Keep a management
   session to each host that does not depend on `wg0`, with console access
   available as a fallback. Record the current generations and confirm how
   to reactivate each one from those sessions.
2. Generate one fresh key with `wg genpsk` into a root-only file under a
   restrictive umask. Provision the same key as a dedicated SOPS secret on
   both hosts. Prefer completing the hybrid SOPS migration for these files
   before provisioning it. A classical encrypted copy of the PSK could
   become another route to decrypting recorded tunnel traffic. Transfer it
   locally or using the verified hybrid SSH key exchange. Keep key material
   out of terminal output, shell history, and the Nix store.
3. In the [serverone peer](../system/hosts/serverone/wireguard.nix) and
   [VPS peer](../system/hosts/vps-proxy/wg-edge.nix), set the peer's
   `presharedKeyFile` to the corresponding SOPS runtime path. Give the
   secret `restartUnits = [ "wireguard-wg0.service" ];` on both hosts so
   later rotations reload it. Keep the existing identities, endpoint, routes
   and firewall rules.
4. Build and stage both system generations. Verify the peer wiring in both
   evaluated configs and extend the server policy check to require the
   PSK secret's restart hook. Confirm the new secret is provisioned for
   each host before switching either peer.

## Cut over and verify

1. From the independent management sessions, switch both hosts within the
   window, one immediately after the other. The peers must use the same
   key for fresh handshakes. Use those same sessions for rollback if needed.
2. Generate traffic over the tunnel and check
   `wg show wg0 latest-handshakes` on both hosts for a handshake after
   the switch. Check tunnel IP reachability and probe the public Headscale
   and Immich HTTPS endpoints from outside. Verify the policy-routed egress
   still uses the VPS. Avoid dumping configurations or preshared keys.
3. If the handshake or service checks fail and the cause cannot be resolved
   within the window, reactivate the previous generation on both hosts.
   Repeat the handshake and reachability checks to confirm recovery.
