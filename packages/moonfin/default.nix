{
  lib,
  stdenv,
  fetchFromGitHub,
  flutter347,
  copyDesktopItems,
  makeDesktopItem,
  wayland-scanner,
  alsa-lib,
  libarchive,
  libdisplay-info,
  libepoxy,
  libglvnd,
  libsecret,
  libxpresent,
  libxscrnsaver,
  mpv-unwrapped,
  sqlite,
  wayland,
  webkitgtk_4_1,
  writeShellScript,
}:

flutter347.buildFlutterApplication (finalAttrs: {
  pname = "moonfin";
  version = "3.2.0";

  src = fetchFromGitHub {
    owner = "Moonfin-Client";
    repo = "Moonfin-Core";
    tag = finalAttrs.version;
    hash = "sha256-aZpkMXgNUaShrEKa2DzCSpXcyQGyfYsgMWImnWhfNO4=";
  };

  pubspecLock = lib.importJSON ./pubspec.lock.json;
  gitHashes = lib.importJSON ./git-hashes.json;

  flutterBuildFlags = [
    "--dart-define=DISTRIBUTION_CHANNEL=linux"
  ];

  customSourceBuilders = {
    media_kit_video =
      { version, src, ... }:
      stdenv.mkDerivation {
        pname = "media_kit_video";
        inherit version src;
        inherit (src) passthru;

        # Import shared mpv without probing its static dependencies.
        postPatch = # sh
          ''
            substituteInPlace "${src.passthru.packageRoot}/linux/CMakeLists.txt" \
              --replace-fail 'pkg_check_modules(mpv IMPORTED_TARGET mpv)' 'cmake_pkg_config(IMPORT mpv REQUIRED)' \
              --replace-fail 'target_compile_options(''${PLUGIN_NAME} PRIVATE "''${mpv_CFLAGS_OTHER}")' "" \
              --replace-fail '"''${mpv_INCLUDE_DIRS}"' ""
          '';

        dontBuild = true;
        installPhase = # sh
          ''
            runHook preInstall
            cp -r . "$out"
            runHook postInstall
          '';
      };
  };

  nativeBuildInputs = [
    copyDesktopItems
    wayland-scanner
  ];

  buildInputs = [
    alsa-lib
    libarchive
    libdisplay-info
    libepoxy
    libglvnd
    libsecret
    libxpresent
    libxscrnsaver
    mpv-unwrapped
    sqlite
    wayland
    webkitgtk_4_1
  ];

  desktopItems = [
    (makeDesktopItem {
      name = "org.moonfin.linux";
      desktopName = "Moonfin";
      genericName = "Jellyfin & Emby Media Client";
      comment = "Jellyfin & Emby media client";
      exec = "moonfin %U";
      icon = "org.moonfin.linux";
      startupWMClass = "org.moonfin.linux";
      categories = [
        "AudioVideo"
        "Video"
      ];
      mimeTypes = [
        "x-scheme-handler/moonfin"
      ];
    })
  ];

  postInstall = # sh
    ''
      install -Dm644 assets/icons/moonfin.png \
        "$out/share/icons/hicolor/512x512/apps/org.moonfin.linux.png"
      install -Dm644 LICENSE "$out/share/licenses/moonfin/LICENSE"
    '';

  passthru.updateScript = import ../lib/make-update-script.nix {
    inherit writeShellScript;
    pkgPath = ./.;
    name = "update-moonfin";
  };

  meta = {
    description = "Cross-platform media client for Jellyfin, Emby, Plex, and Silo";
    homepage = "https://moonfin.io";
    changelog = "https://github.com/Moonfin-Client/Moonfin-Core/releases/tag/${finalAttrs.version}";
    license = lib.licenses.gpl3Plus;
    mainProgram = "moonfin";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
})
