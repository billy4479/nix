{ lib, pkgs, ... }:
{
  polpetta.services.seerr = {
    container = {
      id = 29;
      egress.internet = true;
      entrypoint = [ (lib.getExe pkgs.seerr) ];
      environment = {
        CONFIG_DIRECTORY = "/config";
        PORT = "5055";
      };
      tmpfs = [
        "/tmp:size=128m"
        "/config/cache:size=64m"
      ];
      volumes = [
        {
          hostPath = "/mnt/SSD/apps/seerr";
          containerPath = "/config";
        }
        {
          hostPath = "/mnt/SSD/apps/seerr-logs";
          isCache = true;
          containerPath = "/config/logs";
        }
      ];
    };

    web = {
      port = 5055;
      access = "tailnet-only";
      probe.path = "/api/v1/status";
    };
  };
}
