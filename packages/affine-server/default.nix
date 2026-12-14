{
  lib,
  callPackage,
  stdenv,
  stdenvNoCC,
  fetchFromGitHub,
  rustPlatform,
  nodejs_22,
  nodejs-slim_22,
  yarn-berry_4,
  cacert,
  writableTmpDirAsHomeHook,
  cargo,
  rustc,
  pkg-config,
  openssl,
  jemalloc,
  zstd,
  sqlite,
  prisma_6,
  prisma-engines_6,
  jq,
  findutils,
  makeWrapper,
  autoPatchelfHook,
  writeShellScript,
  buildType ? "stable",
}:
let
  pname = "affine-server";
  version = "0.27.4";

  nodejs = nodejs_22;
  yarn-berry = yarn-berry_4.override { inherit nodejs; };
  supportedArchitectures = builtins.toJSON {
    os = [ "linux" ];
    cpu = [ "x64" ];
    libc = [ "glibc" ];
  };

  src = fetchFromGitHub {
    owner = "toeverything";
    repo = "AFFiNE";
    tag = "v${version}";
    hash = "sha256-MuzQkiiMUrmFVzHCA5l5hzXm7wA7ChPaKzcrJtc1R3Y=";
  };

  cargoDeps = rustPlatform.fetchCargoVendor {
    inherit pname version src;
    hash = "sha256-fQY4DmkbZQljXQzWRNLzaYxdPoenWTbOtjBvqT/HFYE=";
  };

  yarnOfflineCache = stdenvNoCC.mkDerivation {
    name = "${pname}-${version}-yarn-offline-cache";
    inherit src;

    nativeBuildInputs = [
      yarn-berry
      cacert
      writableTmpDirAsHomeHook
    ];

    env.CI = "1";

    buildPhase = # sh
      ''
        runHook preBuild

        mkdir -p "$out/cache"

        yarn config set enableTelemetry false
        yarn config set cacheFolder "$out/cache"
        yarn config set enableGlobalCache false
        yarn config set supportedArchitectures --json '${supportedArchitectures}'

        yarn install --immutable --mode=skip-build

        cp yarn.lock "$out/yarn.lock"

        runHook postBuild
      '';

    dontInstall = true;
    outputHashMode = "recursive";
    outputHash = "sha256-B7NLUNg8/JD4TT+POfg2qlA0IALRnOodojB7o/UKRxo=";
  };

  configureYarnOffline = # sh
    ''
      yarn config set enableTelemetry false
      yarn config set enableGlobalCache false
      yarn config set enableNetwork false
      yarn config set cacheFolder "${yarnOfflineCache}/cache"
      yarn config set supportedArchitectures --json '${supportedArchitectures}'
    '';

  serverNative = stdenv.mkDerivation {
    pname = "${pname}-native";
    inherit version src cargoDeps;

    nativeBuildInputs = [
      nodejs
      yarn-berry
      cargo
      rustc
      rustPlatform.cargoSetupHook
      pkg-config
      writableTmpDirAsHomeHook
    ];

    buildInputs = [
      stdenv.cc.cc.lib
      openssl
      zstd
      sqlite
    ];

    env = {
      CI = "1";
      CARGO_NET_OFFLINE = "true";
      ELECTRON_SKIP_BINARY_DOWNLOAD = "1";
    };

    configurePhase = # sh
      ''
        runHook preConfigure
        ${configureYarnOffline}
        runHook postConfigure
      '';

    buildPhase = # sh
      ''
        runHook preBuild

        yarn workspaces focus @affine/server-native
        yarn workspace @affine/server-native build --target x86_64-unknown-linux-gnu

        runHook postBuild
      '';

    installPhase = # sh
      ''
        runHook preInstall
        install -Dm755 packages/backend/native/server-native.node "$out/server-native.x64.node"
        runHook postInstall
      '';
  };

  frontendAssets = stdenv.mkDerivation {
    pname = "${pname}-frontend";
    inherit version src;

    nativeBuildInputs = [
      nodejs
      yarn-berry
      jq
      writableTmpDirAsHomeHook
    ];

    env = {
      CI = "1";
      ELECTRON_SKIP_BINARY_DOWNLOAD = "1";
      BUILD_TYPE = buildType;
      SKIP_NX_CACHE = "1";
      GITHUB_SHA = "ffffffffffffffffffffffffffffffffffffffff";
    };

    postPatch = # sh
      ''
        tmp=$(mktemp)
        jq 'del(.scripts.postinstall)' packages/backend/server/package.json >"$tmp"
        mv "$tmp" packages/backend/server/package.json
      '';

    configurePhase = # sh
      ''
        runHook preConfigure
        ${configureYarnOffline}
        runHook postConfigure
      '';

    buildPhase = # sh
      ''
        runHook preBuild

        yarn install --immutable
        yarn affine @affine/web build
        yarn affine @affine/admin build
        yarn affine @affine/mobile build

        runHook postBuild
      '';

    installPhase = # sh
      ''
        runHook preInstall

        mkdir -p "$out/static/admin" "$out/static/mobile"
        cp -R packages/frontend/apps/web/dist/. "$out/static/"
        cp -R packages/frontend/admin/dist/. "$out/static/admin/"
        cp -R packages/frontend/apps/mobile/dist/. "$out/static/mobile/"
        find "$out/static" -name '*.map' -type f -delete

        runHook postInstall
      '';
  };
in
stdenv.mkDerivation (finalAttrs: {
  inherit pname version src;

  nativeBuildInputs = [
    nodejs
    yarn-berry
    prisma-engines_6
    jq
    findutils
    makeWrapper
    autoPatchelfHook
    writableTmpDirAsHomeHook
  ];

  buildInputs = [
    stdenv.cc.cc.lib
    openssl
    jemalloc
    zstd
    sqlite
  ];

  env = {
    CI = "1";
    ELECTRON_SKIP_BINARY_DOWNLOAD = "1";
    BUILD_TYPE = buildType;
    SKIP_NX_CACHE = "1";
    GITHUB_SHA = "ffffffffffffffffffffffffffffffffffffffff";
    PRISMA_SKIP_POSTINSTALL_GENERATE = "true";
  };

  postPatch = # sh
    ''
      # Only bundle the x86_64 native addon; upstream's index.js statically
      # requires arm64 and armv7 binaries as well.
      printf "module.exports = require('./server-native.x64.node');\n" > packages/backend/native/index.js

      # Generate the GraphQL schema in memory rather than writing src/schema.gql
      # into the read-only Nix store at startup.
      substituteInPlace packages/backend/server/src/base/graphql/index.ts \
        --replace-fail 'autoSchemaFile: join(' 'autoSchemaFile: true || join('

      # Point schema.prisma at the native target only so prisma generate uses
      # Nixpkgs' prisma-engines_6 instead of looking for Debian/arm64 binaries.
      substituteInPlace packages/backend/server/schema.prisma \
        --replace-fail 'binaryTargets   = ["native", "debian-openssl-3.0.x", "linux-arm64-openssl-3.0.x"]' \
        'binaryTargets   = ["native"]'

      # Avoid requiring yarn in the runtime closure for self-host predeploy, and
      # use Nixpkgs' prisma_6 CLI so it matches prisma-engines_6's RPC protocol.
      substituteInPlace packages/backend/server/scripts/self-host-predeploy.js \
        --replace-fail "execSync('yarn prisma migrate deploy', {" \
        "execSync('${lib.getExe prisma_6} migrate deploy', {" \
        --replace-fail "execSync('yarn cli run', {" \
        "execSync('SERVER_FLAVOR=script node ./dist/main.js run', {" \
        --replace-fail 'execSync(`yarn prisma migrate resolve --rolled-back ''${migration}`, {' \
        'execSync(`${lib.getExe prisma_6} migrate resolve --rolled-back ''${migration}`, {'
    '';

  configurePhase = # sh
    ''
      runHook preConfigure
      ${configureYarnOffline}
      runHook postConfigure
    '';

  buildPhase = # sh
    ''
      runHook preBuild

      yarn workspaces focus @affine/server @types/affine__env
      cp "${serverNative}/server-native.x64.node" ./packages/backend/native/server-native.x64.node
      yarn workspace @affine/server build

      test -f packages/backend/server/dist/main.js

      # Stage production-only node_modules for @affine/server and generate Prisma client.
      yarn workspaces focus @affine/server --production
      yarn workspace @affine/server prisma generate

      runHook postBuild
    '';

  installPhase = # sh
    ''
      runHook preInstall

      appDir="$out/lib/affine-server"
      mkdir -p "$appDir/scripts" "$out/bin"

      cp -R packages/backend/server/dist "$appDir/"
      cp -R packages/backend/server/migrations "$appDir/"
      cp packages/backend/server/schema.prisma "$appDir/"
      cp packages/backend/server/package.json "$appDir/"
      cp packages/backend/server/scripts/self-host-predeploy.js "$appDir/scripts/"
      cp -R node_modules "$appDir/"
      cp -R "${frontendAssets}/static" "$appDir/"

      # Workspace packages are bundled into dist/main.js; remove dangling workspace symlinks.
      rm -rf "$appDir/node_modules/@affine"
      # Prune source maps, type definitions, and unused binaries from runtime files.
      find "$appDir/node_modules" -name '*.map' -type f -delete
      find "$appDir/node_modules" -type f \( -name '*.d.ts' -o -name '*.d.mts' -o -name '*.d.cts' \) -delete
      find "$appDir/node_modules" -type d -name .bin -prune -exec rm -rf {} +
      find "$appDir/node_modules" \( -name '*-linux-*-musl' -o -name '*-linux-arm64-*' -o -name '*-linux-arm-*' -o -name '*.musl.node' \) -prune -exec rm -rf {} +
      find "$appDir/node_modules" -type f \( -name 'libquery_engine*.node' -o -name 'schema-engine*' \) -delete

      install -Dm644 LICENSE "$out/share/licenses/affine-server/LICENSE"
      install -Dm644 packages/backend/server/LICENSE "$out/share/licenses/affine-server/LICENSE-SERVER"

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

  disallowedReferences = [
    nodejs_22
    yarn-berry
    cargo
    rustc
  ];

  passthru = {
    inherit
      cargoDeps
      yarnOfflineCache
      serverNative
      frontendAssets
      ;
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
