{ pkgs, inputs }:
let
  inherit (pkgs) callPackage;
  byparrPackages = callPackage ./byparr {
    inherit (inputs) pyproject-build-systems pyproject-nix uv2nix;
  };
in
rec {
  affine-server = callPackage ./affine-server { };
  agent-exec = callPackage ./agent-exec { };
  agent-preview = callPackage ./agent-preview { };
  agent-vm = callPackage ./agent-vm { };
  aliexpress-cli = callPackage ./aliexpress-cli { };
  amazon-cli = callPackage ./amazon-cli { };
  flectar-mail = callPackage ./flectar-mail { };
  google-sans = callPackage ./google-sans { };
  inherit (byparrPackages) byparr;
  byparr-source = byparrPackages.source;
  byparr-python-env = byparrPackages.pythonEnv;
  byparr-stealthfox = byparrPackages.stealthfox;
  byparr-geoip = byparrPackages.geoip;
  libfprint-gxfp5120 = callPackage ./libfprint-gxfp5120 { };
  libvpl-tools = callPackage ./libvpl-tools { };
  derper = callPackage ./derper { };
  tsidp = callPackage ./tsidp { };
  url-shortener = callPackage ./url-shortener { };
  lunamultiplayer-server = callPackage ./lunamultiplayer-server { };
  searxng-cli = callPackage ./searxng-cli { };
  fritz-rebind-sync = callPackage ./fritz-rebind-sync { };
  t3code = callPackage ./t3code { };
  t3code-desktop = callPackage ./t3code/desktop.nix { inherit t3code; };
  telegram-gate = callPackage ./telegram-gate { };
  wa-crypt-tools = callPackage ./wa-crypt-tools { };
  wa-reader = callPackage ./wa-reader { };
  mircrewrr = callPackage ./mircrewrr { };
  moonfin = callPackage ./moonfin { };
  read-nix-docs = callPackage ./read-nix-docs {
    inherit (inputs) nixpkgs home-manager;
  };
  sdb = callPackage ./sdb { };
  speech = callPackage ./speech { };
  speech-cli = speech.cli;
  tizenbrew-installer = callPackage ./tizenbrew-installer { };
}
