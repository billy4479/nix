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
        # Disable UDP GSO so quic-go does not emit >1280B coalesced skbs over
        # veth that fail DF forwarding onto tailscale0 (MTU 1280).
        QUIC_GO_DISABLE_GSO = "true";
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
      egress = {
        tailnet = true;
      };
      # T3 Code and Syncthing must both own synchronized workspace files so
      # that permission synchronization does not revoke either service's access.
      uid = 5021;
    };

    # Tailnet-only QUIC sync directly to the container IP (10.0.1.2:22000/udp).
    raw = [
      {
        port = 22000;
        proto = "udp";
        access = "tailnet";
        allowedSources = [ "100.64.0.0/10" ];
      }
    ];

    web = {
      port = 8384;
      access = "admin-only";
      probe.path = "/rest/noauth/health";
    };
  };
}
