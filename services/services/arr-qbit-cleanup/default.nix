{
  lib,
  python3,
  stdenvNoCC,
}:
stdenvNoCC.mkDerivation {
  pname = "arr-qbit-cleanup";
  version = "1.0.0";

  src = ./.;

  nativeBuildInputs = [ python3 ];
  buildInputs = [ python3 ];

  doCheck = true;
  checkPhase = # sh
    ''
      runHook preCheck
      python3 -m unittest discover -s . -p 'test_*.py' -v
      runHook postCheck
    '';

  installPhase = # sh
    ''
      runHook preInstall
      install -Dm755 qbit_cleanup.py "$out/scripts/qbit-cleanup"
      patchShebangs "$out/scripts/qbit-cleanup"
      runHook postInstall
    '';

  meta = {
    description = "Radarr/Sonarr custom script that deletes orphaned qBittorrent torrents";
  };
}
