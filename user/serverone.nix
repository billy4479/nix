{ ... }:
{
  imports = [
    # Include only a minimal set of applications
    ./modules/applications/attic.nix
    ./modules/applications/btop.nix
    ./modules/applications/direnv.nix
    ./modules/applications/editor/nvim
    ./modules/applications/git.nix
    ./modules/applications/shell
    ./modules/applications/tmux.nix
    ./modules/applications/terminals/wezterm.nix
    ./modules/scripts/opencloud-upload.nix
    ./modules/scripts/stage-serverone.nix
  ];
}
