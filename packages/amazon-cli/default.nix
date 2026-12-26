{
  byparrUrl ? "https://byparr.polpetta.online",
  lib,
  makeWrapper,
  python3,
  runCommand,
  stdenvNoCC,
}:
let
  pythonEnv = python3.withPackages (ps: [ ps.beautifulsoup4 ]);
  sources = lib.fileset.toSource {
    root = ./.;
    fileset = ./amazon.py;
  };
in
stdenvNoCC.mkDerivation {
  pname = "amazon-cli";
  version = "0.1.0";
  src = sources;

  nativeBuildInputs = [ makeWrapper ];
  buildInputs = [ pythonEnv ];

  installPhase = # sh
    ''
      runHook preInstall
      install -Dm755 amazon.py "$out/bin/amazon-cli"
      runHook postInstall
    '';

  postFixup = # sh
    ''
      wrapProgram "$out/bin/amazon-cli" \
        --set-default BYPARR_URL "${byparrUrl}"
    '';

  passthru.tests.unit =
    runCommand "amazon-cli-tests" { nativeBuildInputs = [ pythonEnv ]; } # sh
      ''
        cp ${./amazon.py} amazon.py
        cp ${./test_amazon.py} test_amazon.py
        python3 -m unittest -v
        touch "$out"
      '';

  meta = {
    description = "CLI for searching Amazon and reading product pages through Byparr";
    mainProgram = "amazon-cli";
  };
}
