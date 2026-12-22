{ pkgs, lib, ... }:
let
  name = "radarr";
  baseHDDDir = "/mnt/HDD/torrent";
  configDir = "/mnt/SSD/apps/${name}";
  qbitCleanup = pkgs.callPackage ./arr-qbit-cleanup { };
  setfacl = lib.getExe' pkgs.acl "setfacl";
  sharedPermissionScript = # sh
    ''
      currentPerm=$(stat -c %u:%g "${baseHDDDir}")
      desiredPerm="0:5000"
      echo "Current permissions of ${baseHDDDir}: $currentPerm"
      if [ "$currentPerm" != "$desiredPerm" ]; then
        echo "Changing permissions for ${baseHDDDir}"
        chown -R "$desiredPerm" "${baseHDDDir}"
        chmod -R g+rwX "${baseHDDDir}"
        chmod g+s "${baseHDDDir}"
        ${setfacl} -R -m d:g:containers:rwX,g:containers:rwX "${baseHDDDir}"
      else
        echo "Permissions for ${baseHDDDir} are good"
      fi
    '';
in
{
  polpetta.services.radarr = {
    container = {
      id = 7;
      egress.internet = true;

      entrypoint = [ (lib.getExe pkgs.radarr) ];
      copyToRoot = [ qbitCleanup ];
      cmd = [
        "-nobrowser"
        "-data=/config"
      ];
      environment = {
        HOME = "/config";
        XDG_CONFIG_HOME = "/config";
        RADARR__AUTH__METHOD = "External";
      };

      # Keep /ping available while torrent-egress restarts the download client.
      dependsOn = [ "jackett" ];

      volumes = [
        {
          hostPath = baseHDDDir;
          sharedDataset = "torrent";
          containerPath = "/data";
          customPermissionScript = sharedPermissionScript;
        }
        {
          hostPath = configDir;
          containerPath = "/config";
        }
        {
          hostPath = "${configDir}-media-cover";
          isCache = true;
          containerPath = "/config/MediaCover";
        }
        {
          hostPath = "${configDir}-logs";
          isCache = true;
          containerPath = "/config/logs";
        }
      ];
    };

    web = {
      port = 7878;
      access = "admin-only";
      integrationClients = [
        "bazarr"
        "seerr"
      ];
      probe.path = "/ping";
    };
  };
}
