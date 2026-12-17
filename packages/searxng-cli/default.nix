{
  lib,
  python3,
  runCommand,
  stdenvNoCC,
}:
let
  sources = lib.fileset.toSource {
    root = ./.;
    fileset = ./searxng.py;
  };
in
stdenvNoCC.mkDerivation {
  pname = "searxng-cli";
  version = "0.2.0";
  src = sources;

  buildInputs = [ python3 ];

  installPhase = # sh
    ''
      runHook preInstall
      install -Dm755 searxng.py "$out/bin/searxng"
      runHook postInstall
    '';

  passthru.tests.unit =
    runCommand "searxng-cli-tests" { nativeBuildInputs = [ python3 ]; } # sh
      ''
        cp ${./searxng.py} searxng.py
        cp ${./test_searxng.py} test_searxng.py
        python3 -m unittest -v
        touch "$out"
      '';

  meta = {
    description = "Minimal Python CLI for SearXNG";
    mainProgram = "searxng";
  };
}
