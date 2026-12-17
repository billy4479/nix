{
  lib,
  rustPlatform,
}:
rustPlatform.buildRustPackage {
  pname = "agent-exec";
  version = "0.1.0";

  src = lib.cleanSource ./.;

  cargoLock.lockFile = ./Cargo.lock;

  meta = {
    description = "Telegram-approved container execution broker and CLI for agents";
    license = lib.licenses.mit;
    mainProgram = "agent-exec";
    platforms = lib.platforms.linux;
  };
}
