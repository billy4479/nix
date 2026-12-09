{
  lib,
  rustPlatform,
}:
rustPlatform.buildRustPackage {
  pname = "container-run";
  version = "0.1.0";

  src = lib.cleanSource ./.;

  cargoLock.lockFile = ./Cargo.lock;

  meta = {
    description = "Minimal pivot_root and closure-mount sandbox launcher for serverone systemd services";
    license = lib.licenses.mit;
    mainProgram = "container-run";
    platforms = lib.platforms.linux;
  };
}
