{
  lib,
  stdenv,
  t3code,
  fetchPnpmDeps,
  pnpm_12,
  pnpmConfigHook,
  nodejs_26,
  nodejs-slim_26,
  electron_44,
  pkg-config,
  libsecret,
  libxkbcommon,
  autoPatchelfHook,
  makeWrapper,
  makeDesktopItem,
  copyDesktopItems,
  gitMinimal,
  gh,
  openssh,
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "t3code-desktop";
  inherit (t3code) version src prePatch;

  pnpmWorkspaces = t3code.pnpmWorkspaces ++ [ "@t3tools/desktop..." ];
  pnpmDeps = fetchPnpmDeps {
    inherit (finalAttrs)
      pname
      version
      src
      prePatch
      pnpmWorkspaces
      ;
    pnpm = pnpm_12;
    fetcherVersion = 5;
    pnpmInstallFlags = t3code.pnpmFetchFlags;
    hash = "sha256-rG/yKyfYzgOBZk4uas57J/nJ7GOcESC2vovU0KDcrVU=";
  };

  strictDeps = true;
  nativeBuildInputs = [
    nodejs_26
    pnpm_12
    pnpmConfigHook
    pkg-config
    autoPatchelfHook
    makeWrapper
    copyDesktopItems
  ];
  buildInputs = [
    libsecret
    libxkbcommon
    stdenv.cc.cc.lib
  ];
  env = {
    pnpm_config_verify_deps_before_run = "false";
    ELECTRON_SKIP_BINARY_DOWNLOAD = "1";
  };

  postPatch = # sh
    ''
      # Use the same Node runtime as the web package, including for its native addons.
      substituteInPlace apps/desktop/src/backend/DesktopBackendConfiguration.ts \
        --replace-fail 'executablePath: process.execPath,' \
        'executablePath: "${lib.getExe nodejs-slim_26}",' \
        --replace-fail 'ELECTRON_RUN_AS_NODE: "1",' 'ELECTRON_RUN_AS_NODE: undefined,'
    '';

  buildPhase = # sh
    ''
      runHook preBuild

      node scripts/update-release-package-versions.ts ${finalAttrs.version}
      cp ${./stage-runtime.mjs} apps/server/stage-runtime.mjs
      node apps/server/stage-runtime.mjs "$TMPDIR/runtime" desktop
      pnpm --dir "$TMPDIR/runtime" install --prod --offline --frozen-lockfile --ignore-scripts

      # Call the desktop packer directly: the workspace build task would also
      # rebuild the server and renderer, which we already have in t3code.
      pushd apps/desktop
      node scripts/build-browser-secret.mjs
      node scripts/build-preview-annotation-css.mjs
      ../../node_modules/.bin/vp pack
      popd

      runHook postBuild
    '';

  installPhase = # sh
    ''
      runHook preInstall

      root="$out/lib/t3code-desktop"
      app="$root/apps/desktop"
      mkdir -p "$app" "$out/bin"
      ln -s ${t3code}/lib/t3code "$root/apps/server"
      cp -R apps/desktop/dist-electron "$TMPDIR/runtime/"{node_modules,package.json} "$app/"
      rm -f "$app/node_modules/"{.modules.yaml,.pnpm-workspace-state-v1.json,.pnpm/lock.yaml}
      find "$app/node_modules" \( -name '*-linux-*-musl' -o -name '*-linux-*-musl@*' \) \
        -prune -exec rm -rf {} +
      # Koffi bundles glibc and musl addons in the same platform package.
      find "$app/node_modules" -type d -path '*/@koromix/koffi-linux-*/musl_*' \
        -prune -exec rm -rf {} +
      find "$app" -name '*.map' -type f -delete
      find "$app" -type d -name .bin -prune -exec rm -rf {} +
      find "$app" -xtype l -delete

      install -Dm644 assets/prod/black-universal-1024.png "$app/prod-resources/icon.png"
      install -Dm644 assets/prod/logo.svg "$out/share/icons/hicolor/scalable/apps/t3code.svg"
      install -Dm755 native/browser-secret/build/${stdenv.hostPlatform.node.arch}/t3-browser-secret \
        "$app/prod-resources/browser-secret/t3-browser-secret"
      install -Dm644 LICENSE "$out/share/licenses/t3code-desktop/LICENSE"

      makeWrapper ${lib.getExe electron_44} "$out/bin/t3code-desktop" \
        --add-flags "$app" \
        --set T3CODE_DISABLE_AUTO_UPDATE true \
        --prefix PATH : ${
          lib.makeBinPath [
            t3code
            gitMinimal
            gh
            openssh
          ]
        }
      runHook postInstall
    '';

  desktopItems = [
    (makeDesktopItem {
      name = "t3code";
      desktopName = "T3 Code";
      exec = "t3code-desktop %U";
      icon = "t3code";
      startupWMClass = "t3code";
      categories = [ "Development" ];
    })
  ];

  disallowedReferences = [
    nodejs_26
    pnpm_12
  ];

  meta = t3code.meta // {
    description = "Desktop interface for T3 Code";
    mainProgram = "t3code-desktop";
  };
})
