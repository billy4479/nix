{
  config,
  domain,
  lib,
  options,
  pkgs,
  ...
}:
let
  name = "affine";
  id = 33;
  # Must match containers/module.nix: uid = 5000 + id, gid = 5000.
  uid = 5000 + id;
  baseDir = "/mnt/SSD/apps/${name}";
  home = "/var/lib/affine";
  # Shared plumbing containers, see services/services/{postgresql,affine-valkey}.
  postgresIp = "10.0.1.130";
  redisIp = "10.0.1.136";

  entrypoint = pkgs.writeShellApplication {
    name = "affine-entrypoint";
    runtimeInputs = [ pkgs.affine-server ];
    text = # sh
      ''
        affine-server-predeploy
        exec affine-server
      '';
  };
in
{
  sops.secrets = lib.mkIf ((options.polpetta or { }) ? containers) {
    affine-db-password.key = "affine/db-password";
    affine-oauth-client-id.key = "affine/oauth-client-id";
    affine-oauth-client-secret.key = "affine/oauth-client-secret";
  };

  sops.templates."affine-env" = lib.mkIf ((options.polpetta or { }) ? containers) {
    content = # sh
      ''
        DATABASE_URL=postgresql://affine:${config.sops.placeholder.affine-db-password}@${postgresIp}:5432/affine
      '';
    restartUnits = [ "${name}.service" ];
  };

  sops.templates."affine-config" = lib.mkIf ((options.polpetta or { }) ? containers) {
    owner = "container-${toString uid}";
    group = "containers";
    mode = "0400";
    restartUnits = [ "${name}.service" ];
    content = builtins.toJSON {
      server = {
        name = "AFFiNE";
        externalUrl = "https://${name}.${domain}";
      };
      # Tailnet-only private instance: disable the 24h anti-spam cooldown on
      # new accounts creating invite links or sharing docs.
      auth.newAccountShareActionDelay = 0;
      # Auth against tsidp (docs/TSIDP.md): callback path is fixed by AFFiNE
      # at https://<host>/oauth/callback.
      oauth.providers.oidc = {
        issuer = "https://idp.${domain}";
        clientId = config.sops.placeholder.affine-oauth-client-id;
        clientSecret = config.sops.placeholder.affine-oauth-client-secret;
        allowPrivateNetwork = true;
        args = {
          scope = "openid profile email";
          claim_id = "sub";
          claim_email = "email";
          claim_name = "preferred_username";
        };
      };
    };
  };

  polpetta.services.${name} = {
    container = {
      inherit id;
      memory = "2g";

      copyToRoot = [ pkgs.tzdata ];
      entrypoint = [ (lib.getExe entrypoint) ];

      environment = {
        HOME = home;
        AFFINE_SERVER_HOST = "0.0.0.0";
        AFFINE_SERVER_PORT = "3010";
        AFFINE_SERVER_EXTERNAL_URL = "https://${name}.${domain}";
        REDIS_SERVER_HOST = redisIp;
        REDIS_SERVER_PORT = "6379";
        AFFINE_INDEXER_ENABLED = "false";
      };

      environmentFiles = [ config.sops.templates."affine-env".path ];

      volumes = [
        {
          hostPath = "${baseDir}/config";
          containerPath = "${home}/.affine/config";
        }
        {
          hostPath = "${baseDir}/storage";
          containerPath = "${home}/.affine/storage";
        }
        {
          hostPath = config.sops.templates."affine-config".path;
          containerPath = "${home}/.affine/config/config.json";
          readOnly = true;
        }
      ];

      dependsOn = [
        "postgresql"
        "affine-valkey"
      ];
    };

    web = {
      port = 3010;
      access = "tailnet-only";
      nginx.extraConfig = ''
        client_max_body_size 262144000;
      '';
      probe.headers = {
        X-Forwarded-Proto = "https";
      };
    };
  };
}
