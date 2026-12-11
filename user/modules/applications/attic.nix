{
  config,
  domain,
  pkgs,
  ...
}:
{
  home.packages = [ pkgs.attic-client ];

  sops.secrets.attic-push-token.key = "attic/push-token";

  sops.templates."attic-config" = {
    path = "${config.xdg.configHome}/attic/config.toml";
    mode = "0400";
    content = # toml
      ''
        default-server = "polpetta"

        [servers.polpetta]
        endpoint = "https://attic.${domain}"
        token = "${config.sops.placeholder.attic-push-token}"
      '';
  };
}
