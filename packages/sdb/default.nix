{
  lib,
  stdenv,
  stdenvNoCC,
  fetchurl,
  autoPatchelfHook,
  installShellFiles,
  unzip,
  testers,
  writeShellScript,
}:

stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "sdb";
  version = "4.2.36";

  src = fetchurl {
    url = "https://download.tizen.org/sdk/tizenstudio/official/binary/sdb_${finalAttrs.version}_ubuntu-64.zip";
    hash = "sha256-rd+CXhqIap8iDLPSh+dEOMrg/6/lghubrKnU9sfeUSQ=";
  };

  sourceRoot = ".";

  nativeBuildInputs = [
    autoPatchelfHook
    installShellFiles
    unzip
  ];

  buildInputs = [
    stdenv.cc.cc.lib
  ];

  dontConfigure = true;
  dontBuild = true;

  installPhase = # sh
    ''
      runHook preInstall

      install -Dm755 data/tools/sdb "$out/bin/sdb"
      installShellCompletion --bash --name sdb data/tools/.sdb-completion.bash

      runHook postInstall
    '';

  passthru = {
    tests.version = testers.testVersion {
      package = finalAttrs.finalPackage;
      command = "sdb version";
    };
    updateScript = import ../lib/make-update-script.nix {
      inherit writeShellScript;
      pkgPath = ./.;
      name = "update-sdb";
    };
  };

  meta = {
    description = "Smart Development Bridge (sdb) for managing Tizen devices";
    homepage = "https://docs.tizen.org/application/tizen-studio/common-tools/smart-development-bridge/";
    license = lib.licenses.unfree;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    mainProgram = "sdb";
    platforms = [ "x86_64-linux" ];
  };
})
