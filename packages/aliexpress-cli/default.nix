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
    fileset = ./aliexpress.py;
  };
in
stdenvNoCC.mkDerivation {
  pname = "aliexpress-cli";
  version = "0.1.0";
  src = sources;

  nativeBuildInputs = [ makeWrapper ];
  buildInputs = [ pythonEnv ];

  installPhase = # sh
    ''
      runHook preInstall
      install -Dm755 aliexpress.py "$out/bin/aliexpress-cli"
      runHook postInstall
    '';

  postFixup = # sh
    ''
      wrapProgram "$out/bin/aliexpress-cli" \
        --set-default BYPARR_URL "${byparrUrl}"
    '';

  passthru.tests.unit =
    runCommand "aliexpress-cli-tests" { nativeBuildInputs = [ pythonEnv ]; } # sh
      ''
        cp ${./aliexpress.py} aliexpress.py
        cp ${./test_aliexpress.py} test_aliexpress.py
        python3 -m unittest -v
        touch "$out"
      '';

  meta = {
    description = "CLI for searching AliExpress and reading product pages through Byparr";
    mainProgram = "aliexpress-cli";
  };
}
