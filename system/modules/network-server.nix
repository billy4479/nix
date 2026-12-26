{ lib, ... }:
{
  # Use systemd-networkd and systemd-resolved on servers instead of
  # NetworkManager. Keep wireguard-*.service (not networkd netdev) so
  # postSetup routing rules, edge-forwarding, node-exporter, and sops
  # restartUnits keep working as expected.
  networking = {
    useNetworkd = true;
    useDHCP = lib.mkDefault true;
    wireguard.useNetworkd = false;
  };
  services.resolved.enable = true;
}
