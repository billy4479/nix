{ pkgs, ... }:
{
  imports = [
    ./agent-up.nix
    ./browser
    ./btop.nix
    ./direnv.nix
    ./editor/nvim
    ./editor/opencode
    ./editor/vscodium
    ./games
    ./git.nix
    ./office.nix
    ./qimgv.nix
    ./shell
    ./spotify.nix
    ./ncspot.nix
    ./terminals/kitty.nix
    ./terminals/konsole
    ./terminals/wezterm.nix
    ./t3code.nix
    ./tmux.nix
    ./zathura.nix
    ./keepassxc.nix
  ];

  home.packages = with pkgs; [
    telegram-desktop
    discord
    kdePackages.kate
    kdePackages.ark
    qalculate-gtk
    calix
    gimp3
    inkscape

    ffmpeg
    imagemagick
  ];

  programs.office = {
    enableLibreOffice = true;
    enableOnlyOffice = false; # TODO: this doesn't work wery well on nix..
  };

  programs.mpv = {
    enable = true;
    config = {
      profile = "high-quality";
      hwdec = "auto-copy";
      vo = "gpu-next";
    };
  };
}
