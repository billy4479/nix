{
  pkgs,
  lib,
  config,
  options,
  ...
}:
let
  name = "calendar-proxy";
in
{
  sops.secrets.calendar-proxy-env = lib.mkIf ((options.polpetta or { }) ? containers) {
    restartUnits = [ "container-calendar-proxy.service" ];
  };

  polpetta.services.${name} = {
    container = {
      id = 4;
      readOnlyRootfs = true;

      entrypoint = [ (lib.getExe pkgs.calendar-proxy) ];

      environment = {
        PORT = "4479";
        ENV = "prod";
        DONT_LOAD_DOTENV = "1";
      };

      environmentFiles = [ config.sops.secrets.calendar-proxy-env.path ];
    };

    web = {
      port = 4479;
      access = "public";
      # Answers 401 without a token; still proves the server is alive.
      probe.unauth = true;
    };
  };
}
