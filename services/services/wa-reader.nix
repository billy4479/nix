{
  lib,
  pkgs,
  ...
}:
let
  name = "wa-reader";
  port = 4480;
  baseDir = "/mnt/SSD/apps/${name}";
  nginxAddress = "10.0.1.6";
in
{
  polpetta.services.${name} = {
    container = {
      id = 35;
      egress.internet = true;
      memory = "512m";
      entrypoint = [ (lib.getExe' pkgs.wa-reader "wa-reader-server") ];

      environment = {
        WA_READER_LISTEN = ":${toString port}";
        WA_READER_DATA_DIR = "/data";
        WA_READER_ADMIN_PROXY_IPS = nginxAddress;
        TELEGRAM_GATE_SOCKET = "/run/telegram-gate/gate.sock";
      };

      volumes = [
        {
          hostPath = baseDir;
          containerPath = "/data";
        }
        {
          hostPath = "/run/telegram-gate/wa-reader";
          containerPath = "/run/telegram-gate";
          readOnly = true;
          customPermissionScript = ":";
        }
      ];
    };

    web = {
      inherit port;
      access = "admin-only";
      integrationClients = [ "t3code" ];
      probe.path = "/health";
    };
  };
}
