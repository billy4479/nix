{
  buildGoModule,
  fetchFromGitHub,
  fetchurl,
  go_1_27,

  lib,
  writeShellScript,
}:
let
  # tsidp needs Go 1.27.5, newer than the current nixpkgs pin.
  go =
    if lib.versionAtLeast go_1_27.version "1.27.5" then
      go_1_27
    else
      go_1_27.overrideAttrs {
        version = "1.27.5";
        src = fetchurl {
          url = "https://go.dev/dl/go1.27.5.src.tar.gz";
          hash = "sha256-cri6xmlmaxpycG8HA7q/iTbzFhg6/UzcR5rbKlmzR3k=";
        };
      };
in
(buildGoModule.override { inherit go; }) (finalAttrs: {
  pname = "tsidp";
  version = "0.0.23";

  src = fetchFromGitHub {
    owner = "tailscale";
    repo = "tsidp";
    rev = "v${finalAttrs.version}";
    hash = "sha256-Ujf3n9PNFa6+bILxcnGzc/JOoAqKrW5EKhDgXvgFhLw=";
  };

  patches = [
    ./headscale-proxy.patch
    ./public-clients.patch
    ./browser-rp-cors.patch
  ];

  vendorHash = "sha256-rPJ4dg/Kg4s5RwIpzdbq8Z6EZhru1KfVgLkW6OTdc2c=";

  ldflags = [
    "-s"
    "-w"
    "-X github.com/tailscale/tsidp/server.version=${finalAttrs.version}"
  ];

  doCheck = true;

  passthru.updateScript = import ../lib/make-update-script.nix {
    inherit writeShellScript;
    pkgPath = ./.;
    name = "update-tsidp";
  };

  meta = {
    description = "Tailscale OIDC Identity Provider";
    homepage = "https://github.com/tailscale/tsidp";
    license = lib.licenses.bsd3;
    mainProgram = "tsidp";
  };
})
