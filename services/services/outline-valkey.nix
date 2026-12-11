{ pkgs, lib, ... }:
{
  polpetta.services.outline-valkey = {
    container = {
      entrypoint = [ (lib.getExe' pkgs.valkey "valkey-server") ];
      cmd = [
        "--daemonize"
        "no"
        "--bind"
        "0.0.0.0"
        "--protected-mode"
        "no"
        "--save"
        ""
        "--dir"
        "/data"
      ];
      tmpfs = [
        "/tmp:size=128m"
        "/data:size=128m"
      ];
      id = 133;
    };

    # The listen port is implicit in the valkey image; declare it so it can
    # be probed. local raw ports are never tunneled.
    raw = [
      {
        port = 6379;
        access = "local";
        allowedSources = [ "10.0.1.24/32" ];
        probe.enable = true;
      }
    ];
  };
}
