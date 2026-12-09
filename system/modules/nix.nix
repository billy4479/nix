{
  flakeInputs,
  extraConfig,
  lib,
  ...
}:
let
  caches = import ../../flake/caches.nix {
    cudaSupport = extraConfig.hasCuda;
    includeLocalCache = true;
  };
in
{
  imports = [
    flakeInputs.determinate.nixosModules.default
    ./attic-push.nix
  ];

  # Enable automatic post-build pushing once the local Attic cache is configured
  # in flake/caches.nix (i.e. after serverone bootstrap).
  polpetta.atticPush.enable = lib.any (lib.hasPrefix "https://attic.polpetta.online/") caches.substituters;

  # Periodic cleanup with nh instead of the plain `nix.gc` job: besides
  # collecting unreachable store paths, it also drops old generations,
  # which plain `nix-collect-garbage` leaves in place.
  programs.nh.clean = {
    enable = true;
    dates = "weekly";
    extraArgs = "--keep 5 --keep-since 7d";
  };

  nix = {
    # Make the nixpkgs flake input be used for various nix commands
    registry.nixpkgs = {
      from = {
        id = "nixpkgs";
        type = "indirect";
      };
      flake = flakeInputs.nixpkgs;
    };

    settings = caches // {
      # Enable flakes
      experimental-features = [
        "nix-command"
        "flakes"
      ];

      auto-optimise-store = true;
      warn-dirty = false;
      # Determinate Nix sets always-allow-substitutes = true by default, which
      # makes Nix query every substituter for trivial allowSubstitutes = false
      # derivations (systemd units, /etc entries, hm_* files).
      always-allow-substitutes = false;
    };
  };
}
