{
  flakeInputs,
  lib,
  pkgs,
  ...
}:
let
  port = 8080;
  package = flakeInputs.yt.packages.${pkgs.stdenv.hostPlatform.system}.default;
in
{
  polpetta.services.yt = {
    container = {
      id = 37;
      egress.internet = true;

      entrypoint = [ (lib.getExe package) ];

      environment = {
        ADDR = "0.0.0.0:${toString port}";
      };
    };

    web = {
      inherit port;
      access = "tailnet";
      nginx.extraConfig = # nginx
        ''
          proxy_buffering off;
          proxy_read_timeout 30m;
          proxy_send_timeout 30m;
        '';
    };
  };
}
