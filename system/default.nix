{
  pkgs,
  lib,
  extraConfig,
  ...
}:
{
  imports = [
    ./modules/bootloader.nix
    ./modules/secrets.nix
    ./modules/ssh.nix
    (if extraConfig.isServer then ./modules/network-server.nix else ./modules/network-desktop.nix)
  ]
  ++ lib.optionals (!extraConfig.minimal) [
    ./modules/locale.nix
    ./modules/nix.nix
    ./modules/sensors.nix
  ]
  ++ lib.optional extraConfig.bluetooth ./modules/bluetooth.nix;

  # These are packages that I need on all users
  environment.systemPackages = lib.optionals (!extraConfig.minimal) (
    with pkgs;
    [
      neovim
      file

      lsof
      usbutils # lsusb
      net-tools
      sysstat # iostat
      iotop
    ]
  );

  programs.zsh.enable = !extraConfig.minimal;
  # https://nix-community.github.io/home-manager/options.xhtml#opt-programs.zsh.enableCompletion
  environment.pathsToLink = lib.optional (!extraConfig.minimal) "/share/zsh";

  boot.kernel.sysctl = {
    # Raise UDP socket buffer limits (default rmem_max is 212992). tailscaled
    # reports a health warning below 7500000, and QUIC-based apps (syncthing)
    # drop packets without headroom. Value from tailscaled's own recommendation.
    "net.core.rmem_max" = 7500000;
    "net.core.wmem_max" = 7500000;
  }
  // lib.optionalAttrs (!extraConfig.minimal) {
    "kernel.task_delayacct" = 1; # for iotop
  };

  system.stateVersion = "23.11";
}
