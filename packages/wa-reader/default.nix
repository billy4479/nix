{ buildGoModule, lib }:

buildGoModule {
  pname = "wa-reader";
  version = "0.1.0";
  src = ./.;
  vendorHash = "sha256-6IFYLX/T3Ttgl8xlqoJOy5zWPfrbgrc8QPqb6Vlqwe4=";
  subPackages = [
    "cmd/wa-reader-server"
    "cmd/wa-reader"
  ];
  env.CGO_ENABLED = "0";

  # Run unit tests across all internal packages as well as subPackages.
  checkPhase = # sh
    ''
      runHook preCheck
      go test ./...
      runHook postCheck
    '';

  meta = {
    description = "Passive read-only WhatsApp bridge with Telegram approval gate";
    mainProgram = "wa-reader-server";
    platforms = lib.platforms.linux;
  };
}
