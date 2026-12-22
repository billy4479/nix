{
  pkgs,
  lib,
  config,
  options,
  domain,
  ...
}:
let
  name = "mircrewrr";
  baseDir = "/mnt/SSD/apps/${name}";
in
{
  # sops keys (in secrets-repo, serverone.yaml):
  # - mircrewrr/username
  # - mircrewrr/password
  # - mircrewrr/api-key
  # The stack envs are only the initial configuration: once the admin panel
  # has been used, config.json (in the data volume) takes precedence.
  sops.secrets = lib.mkIf ((options.polpetta or { }) ? containers) {
    mircrewrr-username.key = "mircrewrr/username";
    mircrewrr-password.key = "mircrewrr/password";
    mircrewrr-api-key.key = "mircrewrr/api-key";
  };

  sops.templates."mircrewrr-env".content = lib.mkIf ((options.polpetta or { }) ? containers) (
    # sh
    ''
      MIRCREW_USERNAME=${config.sops.placeholder."mircrewrr-username"}
      MIRCREW_PASSWORD=${config.sops.placeholder."mircrewrr-password"}
      MIRCREW_API_KEY=${config.sops.placeholder."mircrewrr-api-key"}
    ''
  );

  sops.templates."mircrewrr-env".restartUnits = lib.mkIf ((options.polpetta or { }) ? containers) [
    "${name}.service"
  ];

  polpetta.services.${name} = {
    container = {
      id = 135;
      egress.internet = true;

      entrypoint = [ (lib.getExe pkgs.mircrewrr) ];

      # Cloudflare Turnstile solves go through the byparr container.
      dependsOn = [ "byparr" ];

      environment = {
        PROXY_PORT = "9696";
        FLARESOLVERR_URL = "https://byparr.${domain}";
      };

      environmentFiles = [ config.sops.templates."mircrewrr-env".path ];

      volumes = [
        {
          hostPath = baseDir;
          containerPath = "/var/lib/mircrewrr";
        }
      ];
    };

    # Torznab for prowlarr/radarr/sonarr and the admin panel both ride on the
    # same port. Keep the API key and allow Arr clients over the bridge.
    web = {
      port = 9696;
      access = "admin-only";
      integrationClients = [
        "radarr"
        "sonarr"
      ];
      probe.path = "/health";
    };
  };
}
