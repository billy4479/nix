{
  lib,
  callPackage,
  stdenv,
  stdenvNoCC,
  dockerTools,
  nodejs-slim_22,
  jemalloc,
  prisma_6,
  prisma-engines_6,
  jq,
  findutils,
  makeWrapper,
  autoPatchelfHook,
  writeShellScript,
}:
let
  pname = "affine-server";
  version = "0.27.4";
  imageDigest = "sha256:c312116a134184947d98749c8a8e29f4e3bc97f4f2a51c9a3497f9baea2eec2b";

  src = dockerTools.pullImage {
    imageName = "ghcr.io/toeverything/affine";
    inherit imageDigest;
    finalImageName = "ghcr.io/toeverything/affine";
    finalImageTag = version;
    os = "linux";
    arch = "amd64";
    hash = "sha256-PtBPprgsFmNAiEnYeCNMzYxYYf/WTqY2Vd4oojhRt64=";
  };
in
stdenvNoCC.mkDerivation (finalAttrs: {
  inherit pname version src;

  nativeBuildInputs = [
    jq
    findutils
    makeWrapper
    autoPatchelfHook
  ];

  buildInputs = [
    stdenv.cc.cc.lib
  ];

  dontConfigure = true;
  dontBuild = true;

  unpackPhase = # sh
    ''
      runHook preUnpack

      mkdir -p image-tar root
      tar -xf "$src" -C image-tar
      while IFS= read -r layer; do
        if tar -tf "image-tar/$layer" app >/dev/null 2>&1; then
          tar -xf "image-tar/$layer" -C root app
        fi
      done < <(jq -r '.[0].Layers[]' image-tar/manifest.json)
      rm -rf image-tar
      test -f root/app/dist/main.js

      runHook postUnpack
    '';

  sourceRoot = "root/app";

  postPatch = # sh
    ''
      # Generate the GraphQL schema in memory rather than writing src/schema.gql
      # into the read-only Nix store at startup.
      substituteInPlace dist/main.js \
        --replace-fail 'autoSchemaFile:' 'autoSchemaFile:true||'

      # Avoid requiring yarn in the runtime closure for self-host predeploy, and
      # use Nixpkgs' prisma_6 CLI so it matches prisma-engines_6's RPC protocol.
      substituteInPlace scripts/self-host-predeploy.js \
        --replace-fail "execSync('yarn prisma migrate deploy', {" \
        "execSync('${lib.getExe prisma_6} migrate deploy', {" \
        --replace-fail "execSync('yarn cli run', {" \
        "execSync('SERVER_FLAVOR=script node ./dist/main.js run', {" \
        --replace-fail 'execSync(`yarn prisma migrate resolve --rolled-back ''${migration}`, {' \
        'execSync(`${lib.getExe prisma_6} migrate resolve --rolled-back ''${migration}`, {'
    '';

  installPhase = # sh
    ''
      runHook preInstall

      appDir="$out/lib/affine-server"
      mkdir -p "$appDir/scripts" "$out/bin"

      cp -R dist migrations node_modules static "$appDir/"
      cp schema.prisma package.json "$appDir/"
      cp scripts/self-host-predeploy.js "$appDir/scripts/"

      # Workspace packages are bundled into dist/main.js; remove dangling workspace symlinks.
      rm -rf "$appDir/node_modules/@affine"
      # Prune source maps, type definitions, and unused binaries from runtime files.
      find "$appDir" -name '*.map' -type f -delete
      find "$appDir/node_modules" -type f \( -name '*.d.ts' -o -name '*.d.mts' -o -name '*.d.cts' \) -delete
      find "$appDir/node_modules" -type d -name .bin -prune -exec rm -rf {} +
      find "$appDir/node_modules" \( -name '*-linux-*-musl' -o -name '*-linux-arm64-*' -o -name '*-linux-arm-*' -o -name '*.musl.node' \) -prune -exec rm -rf {} +
      find "$appDir/node_modules" -type f \( -name 'libquery_engine*.node' -o -name 'schema-engine*' \) -delete

      install -Dm644 LICENSE "$out/share/licenses/affine-server/LICENSE"

      prismaFlags=(
        --set-default NODE_ENV production
        --set PRISMA_SCHEMA_ENGINE_BINARY "${prisma-engines_6}/bin/schema-engine"
        --set PRISMA_QUERY_ENGINE_BINARY "${prisma-engines_6}/bin/query-engine"
        --set PRISMA_QUERY_ENGINE_LIBRARY "${prisma-engines_6}/lib/libquery_engine.node"
        --set PRISMA_FMT_BINARY "${prisma-engines_6}/bin/prisma-fmt"
      )

      makeWrapper "${lib.getExe nodejs-slim_22}" "$out/bin/affine-server" \
        --chdir "$appDir" \
        --set-default LD_PRELOAD "${jemalloc}/lib/libjemalloc.so.2" \
        "''${prismaFlags[@]}" \
        --add-flags "$appDir/dist/main.js"

      makeWrapper "${lib.getExe nodejs-slim_22}" "$out/bin/affine-server-predeploy" \
        --chdir "$appDir" \
        --prefix PATH : "${lib.makeBinPath [ nodejs-slim_22 ]}" \
        "''${prismaFlags[@]}" \
        --add-flags "$appDir/scripts/self-host-predeploy.js"

      makeWrapper "${lib.getExe nodejs-slim_22}" "$out/bin/affine-server-cli" \
        --chdir "$appDir" \
        --set SERVER_FLAVOR script \
        "''${prismaFlags[@]}" \
        --add-flags "$appDir/dist/main.js"

      runHook postInstall
    '';

  passthru = {
    inherit imageDigest;
    tests.server = callPackage ./test.nix { affine-server = finalAttrs.finalPackage; };
    updateScript = import ../lib/make-update-script.nix {
      inherit writeShellScript;
      pkgPath = ./.;
      name = "update-affine-server";
    };
  };

  meta = {
    description = "Self-hosted server for AFFiNE workspace (docs, whiteboards, and databases)";
    homepage = "https://affine.pro/";
    changelog = "https://github.com/toeverything/AFFiNE/releases/tag/v${finalAttrs.version}";
    license = [
      lib.licenses.mit
      lib.licenses.unfree
    ];
    mainProgram = "affine-server";
    platforms = [ "x86_64-linux" ];
  };
})
