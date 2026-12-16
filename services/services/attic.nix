{
  config,
  domain,
  lib,
  options,
  pkgs,
  ...
}:
let
  name = "attic";
  id = 32;
  uid = 5000 + id;
  host = "${name}.${domain}";
  port = 8080;
  # Shared plumbing container, see services/services/postgresql.
  postgresIp = "10.0.1.130";

  # atticd reads database.url exclusively from server.toml (no env override),
  # so render server.toml via sops.templates to keep the PostgreSQL password
  # out of the Nix store.
  mkServerConfig =
    dbUrl: # toml
    ''
      listen = "0.0.0.0:${toString port}"
      # Nginx enforces the Host header and tailnet ACL; leaving allowed-hosts
      # empty also lets the host blackbox probe reach 10.0.1.32:8080 directly.
      allowed-hosts = []
      api-endpoint = "https://${host}/"

      [database]
      url = "${dbUrl}"

      [storage]
      type = "local"
      path = "/data/storage"

      # Larger chunks (1 MiB avg vs 64 KiB) cut HDD file count and DB row churn
      # by ~16x for large store paths while still deduplicating big closures.
      [chunking]
      nar-size-threshold = ${toString (1024 * 1024)}
      min-size = ${toString (256 * 1024)}
      avg-size = ${toString (1024 * 1024)}
      max-size = ${toString (4 * 1024 * 1024)}

      [garbage-collection]
      interval = "12 hours"
      default-retention-period = "3 months"
    '';
in
{
  sops.secrets = lib.mkIf ((options.polpetta or { }) ? containers) {
    attic-token-rs256-secret.key = "attic/token-rs256-secret";
    attic-db-password.key = "attic/db-password";
  };

  sops.templates."attic-env" = lib.mkIf ((options.polpetta or { }) ? containers) {
    content = # sh
      ''
        ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=${config.sops.placeholder.attic-token-rs256-secret}
      '';
    restartUnits = [ "${name}.service" ];
  };

  sops.templates."attic-server.toml" = lib.mkIf ((options.polpetta or { }) ? containers) {
    owner = "container-${toString uid}";
    group = "containers";
    mode = "0400";
    restartUnits = [ "${name}.service" ];
    content = mkServerConfig "postgres://attic:${config.sops.placeholder.attic-db-password}@${postgresIp}:5432/attic";
  };

  polpetta.services.${name} = {
    container = {
      inherit id;
      memory = "2g";
      copyToRoot = [ pkgs.attic-server ];
      entrypoint = [
        (lib.getExe' pkgs.attic-server "atticd")
        "--mode"
        "monolithic"
        "-f"
        "/etc/attic/server.toml"
      ];
      environmentFiles = [ config.sops.templates."attic-env".path ];
      volumes = [
        {
          hostPath = "/mnt/HDD/apps/${name}";
          containerPath = "/data";
        }
        {
          hostPath = config.sops.templates."attic-server.toml".path;
          containerPath = "/etc/attic/server.toml";
          readOnly = true;
        }
      ];

      dependsOn = [ "postgresql" ];
    };

    web = {
      inherit port;
      access = "tailnet";
      domain = host;
      probe.unauth = true;
      nginx.extraConfig = ''
        client_max_body_size 0;
        proxy_request_buffering off;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
      '';
    };
  };
}
