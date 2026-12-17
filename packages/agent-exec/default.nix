{ buildGoModule, lib }:

buildGoModule {
  pname = "agent-exec";
  version = "0.1.0";
  src = ./.;
  vendorHash = null;
  env.CGO_ENABLED = "0";

  meta = {
    description = "Telegram-approved container execution broker and CLI for agents";
    mainProgram = "agent-exec";
    platforms = lib.platforms.linux;
  };
}
