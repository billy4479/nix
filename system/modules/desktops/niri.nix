{ pkgs, ... }:
{
  programs.niri = {
    enable = true;
    useNautilus = false;
  };

  # programs.niri enables gnome-keyring by default, which starts it via PAM
  # and registers org.freedesktop.secrets on D-Bus, blocking KeePassXC.
  services.gnome.gnome-keyring.enable = false;

  xdg.portal = {
    enable = true;

    extraPortals = with pkgs; [
      xdg-desktop-portal-gnome
      xdg-desktop-portal-gtk
    ];

    config.niri = {
      "org.freedesktop.impl.portal.FileChooser" = "gtk";
      "org.freedesktop.impl.portal.Access" = "gtk";
      "org.freedesktop.impl.portal.Notification" = "gtk";
    };
  };

  # FIXME: WHY
  environment.systemPackages = [ pkgs.nautilus ];

  services.displayManager.defaultSession = "niri";
}
