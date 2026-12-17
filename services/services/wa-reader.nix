{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  name = "wa-reader";
  port = 4480;
  baseDir = "/mnt/SSD/apps/${name}";
  hasContainers = (options.polpetta or { }) ? containers;
  nginxAddress = "10.0.1.6";
in
{
  # Reuses the existing telegram-bot/token and telegram-bot/chat-id sops secrets
  # declared in system/hosts/serverone/monitoring.nix.
  sops.templates."wa-reader-env" = lib.mkIf hasContainers {
    content = # sh
      ''
        TELEGRAM_BOT_TOKEN=${config.sops.placeholder."telegram-bot-token"}
        TELEGRAM_CHAT_ID=${config.sops.placeholder."telegram-bot-chat-id"}
      '';
    restartUnits = [ "${name}.service" ];
  };

  polpetta.services.${name} = {
    container = {
      id = 35;
      memory = "512m";
      entrypoint = [ (lib.getExe' pkgs.wa-reader "wa-reader-server") ];

      environment = {
        WA_READER_LISTEN = ":${toString port}";
        WA_READER_DATA_DIR = "/data";
        WA_READER_ADMIN_PROXY_IPS = nginxAddress;
      };

      environmentFiles = [ config.sops.templates."wa-reader-env".path ];

      volumes = [
        {
          hostPath = baseDir;
          containerPath = "/data";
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
