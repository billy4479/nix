{
  flakeInputs,
  pkgs,
  lib,
  config,
  ...
}:
{
  imports = [
    ./hardware-configuration.nix
    ./minimal.nix
    ./sni-demux.nix
    ./derper-stun.nix
    ./derper-derp.nix
    ./wg-edge.nix
    ./public-health-monitor.nix
    ../../../services/module.nix

    # Imported for the edge DNAT projection only (public raw ports). Service
    # files gate everything container- or host-specific on
    # nerdctl-containers, so this evaluation is inert beyond
    # polpetta.services.
    ../../../services/services

  ];

  sops.secrets.user_password.neededForUsers = true;

  zramSwap.enable = true;
  services.smartd.enable = lib.mkForce false;

  # IONOS boots this VPS with SeaBIOS (Legacy BIOS) when no ISO is attached,
  # and OVMF (UEFI) when a recovery ISO is mounted. Install hybrid GRUB so
  # both firmware modes boot directly without manual console intervention.
  boot.loader = {
    systemd-boot.enable = lib.mkForce false;
    efi.canTouchEfiVariables = lib.mkForce false;
    grub = {
      enable = true;
      device = "/dev/vda";
      efiSupport = true;
      efiInstallAsRemovable = true;
    };
  };

  services.prometheus.exporters.node = {
    enable = true;
    listenAddress = "10.100.0.1";
    enabledCollectors = [ "systemd" ];
  };

  systemd.services.prometheus-node-exporter = {
    after = [ "wireguard-wg0.service" ];
    requires = [ "wireguard-wg0.service" ];
  };

  networking.firewall.interfaces.wg0.allowedTCPPorts = [
    config.services.prometheus.exporters.node.port
  ];

  users = {
    mutableUsers = false;
    users = {
      billy = {
        name = "billy";
        description = "Billy Panciotto";
        isNormalUser = true;
        uid = 1000;

        shell = pkgs.bashInteractive;

        hashedPasswordFile = config.sops.secrets.user_password.path;
        openssh.authorizedKeys.keys = [
          (builtins.readFile "${flakeInputs.secrets-repo}/public_keys/ssh/billy_computerone.pub")
          (builtins.readFile "${flakeInputs.secrets-repo}/public_keys/ssh/billy_portatilo.pub")
          (builtins.readFile "${flakeInputs.secrets-repo}/public_keys/ssh/openchamber.pub")
        ];

        extraGroups = [
          "wheel"
        ];
      };
    };
  };

  networking = {
    hostName = "vps-proxy";
  };
}
