{
  pkgs,
  lib,
  ...
}:
{
  polpetta.services.syncthing = {
    container = {
      entrypoint = [ (lib.getExe pkgs.syncthing) ];
      environment = {
        HOME = "/var/syncthing";
        XDG_CACHE_HOME = "/tmp";
        STHOMEDIR = "/var/syncthing/config";
        STGUIADDRESS = "0.0.0.0:8384";
      };

      volumes = [
        {
          hostPath = "/mnt/SSD/apps/syncthing";
          containerPath = "/var/syncthing/config";
        }
        {
          hostPath = "/mnt/HDD/apps/syncthing";
          sharedDataset = "syncthing";
          containerPath = "/var/syncthing/Sync";
        }
        {
          hostPath = "/mnt/SSD/apps/workspaces/code";
          sharedDataset = "workspaces";
          containerPath = "/var/syncthing/Sync/code";
        }
        {
          hostPath = "/mnt/SSD/apps/workspaces/nix";
          sharedDataset = "workspaces";
          containerPath = "/var/syncthing/Sync/nix";
        }
        {
          hostPath = "/mnt/SSD/agent-config";
          sharedDataset = "agent-config";
          containerPath = "/var/syncthing/Sync/agent-config";
          # Shared with T3 Code; retain the migration's ownership/ACLs.
          customPermissionScript = ":";
        }
      ];

      id = 2;
      # Match tailscale0's 1280 MTU on eth0 itself so quic-go's IP_PMTUDISC_PROBE
      # socket gets EMSGSIZE on >1280B packets and falls back to 1200B.
      mtu = 1280;
      egress = {
        tailnet = true;
      };
      # T3 Code and Syncthing must both own synchronized workspace files so
      # that permission synchronization does not revoke either service's access.
      uid = 5021;
    };

    # Tailnet-only sync directly to the container IP (10.0.1.2).
    # Clients use QUIC over Tailscale; TCP is restricted to pixel-10a as a
    # workaround for QUIC over Android's Tailscale TUN (see docs/SYNCTHING.md).
    raw = [
      {
        port = 22000;
        proto = "udp";
        access = "tailnet";
        allowedSources = [ "100.64.0.0/10" ];
      }
      {
        port = 22000;
        proto = "tcp";
        access = "tailnet";
        allowedSources = [ "100.64.0.1/32" ];
      }
    ];

    web = {
      port = 8384;
      access = "admin-only";
      probe.path = "/rest/noauth/health";
    };
  };
}
