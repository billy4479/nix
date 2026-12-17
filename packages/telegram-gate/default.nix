{ buildGoModule, lib }:

buildGoModule {
  pname = "telegram-gate";
  version = "0.1.0";
  src = ./.;
  vendorHash = null;
  env.CGO_ENABLED = "0";

  meta = {
    description = "Shared Telegram inline-keyboard approval broker over Unix sockets";
    mainProgram = "telegram-gate";
    platforms = lib.platforms.linux;
  };
}
