{ pkgs, lib, ... }:
let
  name = "bazarr";
  baseHDDDir = "/mnt/HDD/torrent";
  configDir = "/mnt/SSD/apps/${name}";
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
  polpetta.services.bazarr = {
    container = {
      id = 36;
      egress.internet = true;

      entrypoint = [ (lib.getExe pkgs.bazarr) ];
      cmd = [
        "--no-update"
        "-c"
        "/config"
        "-p"
        "6767"
      ];
      environment = {
        HOME = "/config";
        XDG_CONFIG_HOME = "/config";
      };

      dependsOn = [
        "radarr"
        "sonarr"
      ];

      tmpfs = [ "/tmp:size=256m" ];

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
          hostPath = "${configDir}-cache";
          isCache = true;
          containerPath = "/config/cache";
        }
        {
          hostPath = "${configDir}-logs";
          isCache = true;
          containerPath = "/config/log";
        }
      ];
    };

    web = {
      port = 6767;
      access = "admin-only";
      probe.path = "/api/system/ping";
    };
  };
}
