{
  pkgs,
  domain,
  lib,
  config,
  options,
  ...
}:
let
  name = "immich-server";
  baseHDDDir = "/mnt/HDD/apps/immich";
in
{
  sops.secrets.immich-db-password = lib.mkIf ((options.polpetta or { }) ? containers) {
    key = "immich/db-password";
  };

  sops.templates."immich-env" = lib.mkIf ((options.polpetta or { }) ? containers) {
    content = # sh
      ''
        DB_PASSWORD=${config.sops.placeholder.immich-db-password}
      '';
    restartUnits = [ "${name}.service" ];
  };

  polpetta.services.${name} = {
    container = {
      entrypoint = [ (lib.getExe pkgs.immich) ];

      id = 3;
      egress.internet = true;
      memory = "4g";
      volumes = [
        {
          hostPath = "${baseHDDDir}/upload";
          containerPath = "/usr/src/app/upload";
        }
        {
          hostPath = "/etc/localtime";
          containerPath = "/etc/localtime";
          readOnly = true;
        }
        {
          hostPath = "/mnt/HDD/generic/Giacomo/Archive/Foto Jack";
          sharedDataset = "hdd-generic";
          containerPath = "/mnt/media/Foto Jack Archivio";
          readOnly = true;
        }
        {
          hostPath = "/mnt/HDD/generic/Edo/foto - edo - archivio";
          sharedDataset = "hdd-generic";
          containerPath = "/mnt/media/Foto Edo Archivio";
          readOnly = true;
        }
      ];
      environmentFiles = [
        config.sops.templates."immich-env".path
      ];
      environment = {
        HOME = "/tmp";
        DB_USERNAME = "immich";
        DB_DATABASE_NAME = "immich";
        DB_PORT = "5432";

        DB_HOSTNAME = "10.0.1.130";
        REDIS_HOSTNAME = "10.0.1.129";
        REDIS_PORT = "6379";

        IMMICH_HOST = "0.0.0.0";
        IMMICH_PORT = "2283";
        IMMICH_MEDIA_LOCATION = "/usr/src/app/upload";
        IMMICH_BUILD_DATA = "${pkgs.immich}/lib/node_modules/immich/build";
        IMMICH_MACHINE_LEARNING_URL = "https://immich-ml.${domain}";

        PATH = lib.makeBinPath [
          pkgs.coreutils
          pkgs.jellyfin-ffmpeg
        ];
        FFMPEG_PATH = lib.getExe pkgs.jellyfin-ffmpeg;
        FFPROBE_PATH = lib.getExe' pkgs.jellyfin-ffmpeg "ffprobe";
      };
      dependsOn = [
        "immich-redis"
        "postgresql"
        "immich-ml"
      ];
    };

    web = {
      port = 2283;
      access = "tailnet-only";
      # Historical domain: the UI is served under `immich`, not the container
      # name.
      domain = "immich.${domain}";

      # / and /health answer 200 with the SPA's HTML shell; the API ping is
      # the only unauthenticated endpoint that actually reports health.
      probe.path = "/api/server/ping";
      nginx.extraConfig = ''
        client_max_body_size 50000M;
        proxy_request_buffering off;
        proxy_read_timeout 3600;
        send_timeout 3600;
      '';
    };
  };
}
