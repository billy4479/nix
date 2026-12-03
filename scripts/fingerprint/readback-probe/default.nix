{
  lib,
  stdenv,
  buildPackages,
  fetchFromGitHub,
  glib,
  kernel,
  mbedtls,
  pkg-config,
}:
let
  reference = fetchFromGitHub {
    owner = "strenica";
    repo = "gxfp5120-linux";
    rev = "629bad01c7427e1bf2970de5813e50aa4fdde0b5";
    hash = "sha256-tE6zvmYLNN5AJtzz4oDf7KuIK6K/ZOl0bh5owxs/Wlk=";
  };
in
stdenv.mkDerivation {
  pname = "gxfp-readback-probe";
  version = "6";
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ./.
      ../spi
      ../version-probe/run.sh
    ];
  };
  nativeBuildInputs = [ pkg-config ];
  buildInputs = [ glib ];
  nativeCheckInputs = [
    buildPackages.openssl
    buildPackages.python3
    buildPackages.shellcheck
  ];
  dontPatchShebangs = true;
  NIX_CFLAGS_COMPILE = "-I${mbedtls}/include";
  NIX_LDFLAGS = "-L${mbedtls}/lib";
  buildPhase = # sh
    ''
      runHook preBuild
      reference_dir=${reference}/driver/gxfp5120
      read -ra glib_cflags <<<"$(pkg-config --cflags gio-2.0)"
      read -ra glib_libs <<<"$(pkg-config --libs glib-2.0)"
      $CC -std=c11 -O2 -Wall -Wextra -Werror "''${glib_cflags[@]}" -I"$reference_dir" -c \
        readback-probe/reference.c "$reference_dir/gxfp5120-image.c" \
        "$reference_dir/goodix_sift.c" "$reference_dir/fastbrief/sigfm.c"
      sed -E 's/([0-9a-f]{2})/0x\1,/g' "$reference_dir/cc90.hex" >config-frame.inc
      $CC -std=c11 -O2 -Wall -Wextra -Werror -I. -c readback-probe/configuration.c
      matcher=(configuration.o reference.o gxfp5120-image.o goodix_sift.o sigfm.o "''${glib_libs[@]}")
      $CC -std=c11 -O2 -Wall -Wextra -Werror readback-probe/protocol.c readback-probe/probe.c \
        readback-probe/session.c spi/queries.c spi/transport.c "''${matcher[@]}" \
        -lmbedtls -lmbedx509 -lmbedcrypto -lm -o readback-probe-bin
      runHook postBuild
    '';
  doCheck = true;
  checkPhase = # sh
    ''
      runHook preCheck
      $CC -std=c11 -O2 -Wall -Wextra -Werror readback-probe/protocol.c readback-probe/test_protocol.c spi/queries.c -o test-protocol
      ./test-protocol
      $CC -std=c11 -O2 -Wall -Wextra -Werror readback-probe/test_image.c -o test-image
      ./test-image
      $CC -std=c11 -O2 -Wall -Wextra -Werror readback-probe/test_configuration.c configuration.o -o test-configuration
      ./test-configuration
      $CC -std=c11 -O2 -Wall -Wextra -Werror readback-probe/test_compare.c -lm -o test-compare
      ./test-compare
      $CC -std=c11 -O2 -Wall -Wextra -Werror spi/transport.c spi/queries.c spi/test_transport.c -Wl,--wrap=ioctl -o test-transport
      ./test-transport
      $CC -std=c11 -O2 -Wall -Wextra -Werror readback-probe/protocol.c readback-probe/probe.c readback-probe/session.c readback-probe/mock_transport.c spi/queries.c "''${matcher[@]}" -lmbedtls -lmbedx509 -lmbedcrypto -lm -o test-probe
      python readback-probe/test_probe.py ./test-probe
      $CC -std=c11 -O2 -Wall -Wextra -Werror -DKEY_PATH='"test-psk.bin"' readback-probe/session.c readback-probe/test_session.c readback-probe/protocol.c "''${matcher[@]}" -lmbedtls -lmbedx509 -lmbedcrypto -lm -o test-session
      python readback-probe/test_session.py ./test-session
      python readback-probe/test_runner.py version-probe/run.sh
      bash -n version-probe/run.sh
      shellcheck version-probe/run.sh
      ./readback-probe-bin --help
      runHook postCheck
    '';
  installPhase = # sh
    ''
      runHook preInstall
      mkdir -p "$out/source/spi" "$out/source/readback-probe" "$out/source/version-probe"
      install -m 555 readback-probe-bin "$out/readback-probe"
      install -m 555 version-probe/run.sh "$out/run.sh"
      cp readback-probe/README.md "$out/README.md"
      cp version-probe/run.sh "$out/source/version-probe/"
      cp spi/* "$out/source/spi/"
      cp readback-probe/* "$out/source/readback-probe/"
      cp -r ${reference}/LICENSE "$reference_dir" "$out/source/"
      printf '%s\n' readback >"$out/probe-kind"
      printf '%s\n' '${kernel.modDirVersion}' >"$out/kernel-release"
      printf '%s\n' '${kernel.outPath}' >"$out/kernel-path"
      runHook postInstall
    '';
  # The binary must be stripped before its digest is recorded.
  postFixup = # sh
    ''
      cd "$out"
      find . -type f ! -name SHA256SUMS -printf '%P\0' | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS
      sha256sum --check --status SHA256SUMS
    '';
  meta = {
    description = "Fixed private existing-key readback probe for portatilo's GXFP5120";
    platforms = [ "x86_64-linux" ];
    license = with lib.licenses; [
      mit
      lgpl21Plus
    ];
  };
}
