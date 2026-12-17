{
  lib,
  fetchFromGitHub,
  rustPlatform,
  pkg-config,
  makeBinaryWrapper,
  aws-lc,
  dbus,
  fontconfig,
  libglvnd,
  libx11,
  libxcb,
  libxcursor,
  libxi,
  libxkbcommon,
  pdfium,
  sqlite,
  vulkan-loader,
  wayland,
  xdg-utils,
  python3,
  runCommand,
  writeShellScript,
}:

let
  # Slint, winit, fontique, and wgpu dlopen display, font, and GPU libraries at
  # runtime. Adding them to the binary's rpath avoids leaking LD_LIBRARY_PATH to
  # child processes such as xdg-open or gpg.
  runtimeLibs = [
    fontconfig
    libglvnd
    libx11
    libxcb
    libxcursor
    libxi
    libxkbcommon
    vulkan-loader
    wayland
  ];
in
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "flectar-mail";
  version = "0.1.0-beta.1";

  src = fetchFromGitHub {
    owner = "flectar";
    repo = "mail";
    tag = "v${finalAttrs.version}";
    hash = "sha256-MFLPo4pgiLPs6rQ9RgD4sv4P9Px3Qzj4il2KmTD44L0=";
  };

  cargoHash = "sha256-PmuCdB2f721HQaC95X486pB5d1vUCfASYyWEbO+CwPw=";

  strictDeps = true;

  nativeBuildInputs = [
    makeBinaryWrapper
    pkg-config
    python3
  ];

  buildInputs = [
    aws-lc
    dbus
    fontconfig
    libx11
    libxcb
    libxcursor
    libxi
    libxkbcommon
    sqlite
    wayland
  ];

  cargoBuildFlags = [
    "--bin"
    "flectar-mail"
  ];

  # Upstream's release profile sets lto = "thin" and codegen-units = 1, which
  # drives peak RAM to ~14 GiB during the final codegen/link step.
  env = {
    CARGO_PROFILE_RELEASE_LTO = "off";
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS = "16";
  };

  # Unit/UI tests compile a second large test target and assume a display.
  # Packaging checks run in passthru.tests instead.
  doCheck = false;

  postInstall = # sh
    ''
      install -dm755 "$out/lib/flectar-mail"
      ln -s "${pdfium}/lib/libpdfium.so" "$out/lib/flectar-mail/libpdfium.so"

      install -dm755 "$out/share/applications"
      sed '/^X-AppImage-/d' resources/com.flectar.mail.desktop \
        >"$out/share/applications/com.flectar.mail.desktop"
      install -Dm644 resources/com.flectar.mail.metainfo.xml \
        "$out/share/metainfo/com.flectar.mail.metainfo.xml"
      install -Dm644 resources/app-icon/flectar-mail-masked-512.png \
        "$out/share/icons/hicolor/512x512/apps/com.flectar.mail.png"
      install -Dm644 resources/app-icon/flectar-mail-masked.svg \
        "$out/share/icons/hicolor/scalable/apps/com.flectar.mail.svg"

      install -Dm644 LICENSE "$out/share/licenses/flectar-mail/LICENSE"
      cp -a LICENSES "$out/share/licenses/flectar-mail/LICENSES"
      install -Dm644 resources/fonts/google-sans-flex/OFL.txt \
        "$out/share/licenses/flectar-mail/google-sans-flex/OFL.txt"
      install -Dm644 THIRD_PARTY_NOTICES.md \
        "$out/share/doc/flectar-mail/THIRD_PARTY_NOTICES.md"
    '';

  postFixup = # sh
    ''
      patchelf --add-rpath "${lib.makeLibraryPath runtimeLibs}" "$out/bin/flectar-mail"
      wrapProgram "$out/bin/flectar-mail" \
        --prefix PATH : "${lib.makeBinPath [ xdg-utils ]}"
    '';

  passthru = {
    updateScript = import ../lib/make-update-script.nix {
      inherit writeShellScript;
      pkgPath = ./.;
      name = "update-flectar-mail";
    };

    tests.pdf-preview =
      runCommand "flectar-mail-pdf-preview-test"
        {
          nativeBuildInputs = [ python3 ];
        }
        # sh
        ''
          python3 "${finalAttrs.src}/scripts/test-pdf-preview.py" \
            "${finalAttrs.finalPackage}/bin/flectar-mail"
          touch "$out"
        '';
  };

  meta = {
    description = "Native email client built with Rust, Slint, and Blitz";
    homepage = "https://flectar.com";
    changelog = "https://github.com/flectar/mail/releases/tag/v${finalAttrs.version}";
    license = lib.licenses.agpl3Only;
    mainProgram = "flectar-mail";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
})
