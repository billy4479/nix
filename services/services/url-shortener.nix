{
  config,
  domain,
  lib,
  options,
  pkgs,
  ...
}:
let
  name = "url-shortener";
  host = "s.${domain}";
in
{
  sops.secrets = lib.mkIf ((options.polpetta or { }) ? containers) {
    url-shortener-oauth-client-id.key = "url-shortener/oauth-client-id";
    url-shortener-oauth-client-secret.key = "url-shortener/oauth-client-secret";
  };

  sops.templates."url-shortener-env" = lib.mkIf ((options.polpetta or { }) ? containers) {
    content = # sh
      ''
        OIDC_CLIENT_ID=${config.sops.placeholder.url-shortener-oauth-client-id}
        OIDC_CLIENT_SECRET=${config.sops.placeholder.url-shortener-oauth-client-secret}
      '';
    restartUnits = [ "container-${name}.service" ];
  };

  polpetta.services.${name} = {
    container = {
      id = 31;
      entrypoint = [ (lib.getExe pkgs.url-shortener) ];
      environment = {
        ORIGIN = "https://${host}";
        OIDC_ISSUER = "https://${config.polpetta.services.tsidp.web.domain}";
        DB_PATH = "/data/shortener.sqlite";
      };
      environmentFiles = [ config.sops.templates."url-shortener-env".path ];
      volumes = [
        {
          hostPath = "/mnt/SSD/apps/${name}";
          containerPath = "/data";
        }
      ];
    };

    web = {
      port = 8080;
      access = "public";
      domain = host;
      probe.path = "/healthz";
    };
  };
}
