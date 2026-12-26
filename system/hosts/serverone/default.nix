{
  config,
  flakeInputs,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    ./hardware-configuration.nix

    flakeInputs.disko.nixosModules.disko
    ./disko.nix
    {
      disko.devices.disk = import "${flakeInputs.secrets-repo}/serverone-disks.nix";
    }
    ./storage.nix
    ./data-mounts.nix

    ./users.nix
    ./ssh.nix
    ./wireguard.nix

    ./containers.nix
    ./telegram-gate.nix
    ./agent-exec.nix
    ./agent-vm.nix
    ./samba.nix

    ./monitoring.nix
    ./fritz-rebind.nix

    ../../modules/smartd.nix
    ../../modules/zfs-scrub-notify.nix
    ../../modules/tailscale.nix

    ../../modules/power-management
    ../../modules/graphics/intel.nix
  ];

  zramSwap.enable = true;

  # SMART failures are reported through smartctl_exporter -> Alertmanager;
  # maintenance pings (long self-test and scrub start/finish) go straight
  # to Telegram instead.
  services.smartd.telegramNotify.enable = false;
  services.smartd.longTestNotify.enable = true;
  services.zfs.scrubTelegramNotify.enable = true;

  networking = {
    hostId = "d3cb129c";
    hostName = "serverone";
    useDHCP = false;
    interfaces.enp2s0 = {
      useDHCP = true;
      wakeOnLan.enable = true;
    };
    nameservers = [
      "8.8.8.8"
      "1.1.1.1"
    ];
  };

  # Provision the wildcard lineage before deploying (docs/AGENT_PREVIEW.md).
  polpetta.agentPreview.enable = true;

  services.tailscale = {
    extraSetFlags = [
      (
        # Headscale's file policy limits the generated admin route to group:admin.
        "--advertise-routes=10.0.1.0/24"
        + lib.optionalString config.polpetta.generated.adminIngress.enable ",${config.polpetta.generated.adminIngress.address}/32"
      )
      "--advertise-exit-node"
      # Preserve client source IPs for subnet-routed traffic: tsidp's WhoIs
      # (X-Real-IP through nginx) needs real 100.64.0.0/10 addresses, and the
      # generated nginx ACLs rely on them to tell tailnet clients apart from
      # LAN ones. Reply traffic flows back via conntrack and firewall.nix.
      "--snat-subnet-routes=false"
      "--netfilter-mode=on"
    ];
    useRoutingFeatures = lib.mkForce "server";
  };

  systemd.services.tailscaled.environment = {
    TS_DEBUG_FIREWALL_MODE = "nftables";
    # Prevent TUN UDP GRO from coalescing >1280B UDP skbs on tailscale0 that
    # stall QUIC handshakes when forwarded into containers (e.g. syncthing).
    TS_TUN_DISABLE_UDP_GRO = "true";
  };

  systemd.services.tailscaled-autoconnect = {
    wants = [
      "headscale.service"
      "nginx.service"
    ];
    after = [
      "headscale.service"
      "nginx.service"
    ];
  };

  # Bound host nix-daemon builds triggered by t3code so a runaway build cannot
  # starve database/media workloads or ZFS ARC.
  systemd.services.nix-daemon.serviceConfig = {
    MemoryHigh = "8G";
    MemoryMax = "10G";
    CPUQuota = "400%";
  };

  # Include the CUDA binary cache on serverone's nix-daemon so hostNixDaemon
  # containers (t3code) can substitute CUDA packages without enabling
  # cudaSupport across serverone's own pkgs.
  nix.settings =
    let
      baseCaches = import ../../../flake/caches.nix { };
      cudaCaches = import ../../../flake/caches.nix { cudaSupport = true; };
    in
    {
      substituters = lib.subtractLists baseCaches.substituters cudaCaches.substituters;
      trusted-public-keys = lib.subtractLists baseCaches.trusted-public-keys cudaCaches.trusted-public-keys;
    };

  systemd.services.tailscale-ethtool = {
    description = "Configure NIC offloads for Tailscale subnet routing";
    wantedBy = [ "multi-user.target" ];
    after = [ "sys-subsystem-net-devices-enp2s0.device" ];
    bindsTo = [ "sys-subsystem-net-devices-enp2s0.device" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.ethtool}/bin/ethtool -K enp2s0 rx-udp-gro-forwarding on rx-gro-list off";
    };
  };
}
