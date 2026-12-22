{ pkgs, lib, ... }:
let
  name = "jackett";
  configDir = "/mnt/SSD/apps/${name}/config";
in
{
  polpetta.services.jackett = {
    container = {
      egress.internet = true;
      entrypoint = [ (lib.getExe pkgs.jackett) ];
      environment = {
        HOME = "/config";
        XDG_DATA_HOME = "/config";
        XDG_CONFIG_HOME = "/config";
      };

      id = 8;
      dependsOn = [ "byparr" ];

      # Jackett's self-updater cannot install updates over the read-only nix
      # store, but still downloads and extracts each new release into /tmp:
      # it once accumulated >1GB of tmpfs. Updates are disabled in
      # ServerConfig.json; the default tmpfs cap bounds any future leak.
      tmpfs = [
        "/tmp:size=128m"
        "/downloads:size=64m"
      ];

      volumes = [
        {
          hostPath = configDir;
          containerPath = "/config";
        }
      ];
    };

    web = {
      port = 9117;
      access = "admin-only";
      integrationClients = [
        "radarr"
        "sonarr"
      ];
      probe.path = "/health";
    };
  };
}
