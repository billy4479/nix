{ extraConfig, lib, ... }:
let
  monitors = import ../hosts/computerone/monitors.nix {
    inherit (extraConfig) rotateMonitor;
  };
  formatMonitorAttrs =
    f: lib.concatStringsSep "; " (lib.mapAttrsToList (name: m: "${name}:${f m}") monitors);
in
{
  services.displayManager.noctalia-greeter = {
    enable = true;
    settings = {
      session.default = "niri";
      keyboard = {
        layout = "us,it";
        variant = "intl,";
        numlock = true;
      };
      idle.timeout = 300;

      # The greeter has its own compositor and does not read Niri's config;
      # both share system/hosts/computerone/monitors.nix.
      output = lib.optionalAttrs (extraConfig.hostname == "computerone") {
        layout = formatMonitorAttrs (m: "${toString m.x},${toString m.y}");
        transforms = formatMonitorAttrs (m: if m.rotation == 0 then "normal" else toString m.rotation);
        scales = formatMonitorAttrs (m: toString m.scale);
        refresh_rate = formatMonitorAttrs (m: toString m.greeterRefresh);
      };
    };
  };
}
