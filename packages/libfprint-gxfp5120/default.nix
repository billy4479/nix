{
  lib,
  fetchFromGitHub,
  libfprint,
  python3,
}:
let
  gxfp5120Src = fetchFromGitHub {
    owner = "strenica";
    repo = "gxfp5120-linux";
    rev = "629bad01c7427e1bf2970de5813e50aa4fdde0b5";
    hash = "sha256-tE6zvmYLNN5AJtzz4oDf7KuIK6K/ZOl0bh5owxs/Wlk=";
  };
in
libfprint.overrideAttrs (old: {
  pname = "libfprint-gxfp5120";

  nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ python3 ];

  postPatch =
    (old.postPatch or "")
    # sh
    + ''
      cp -r ${gxfp5120Src}/driver/gxfp5120 libfprint/drivers/gxfp5120
      chmod -R u+w libfprint/drivers/gxfp5120
      cp ${./gxfp5120-calib.c} libfprint/drivers/gxfp5120/gxfp5120-calib.c
      sed -E 's/([0-9a-f]{2})/0x\1,/g' \
        libfprint/drivers/gxfp5120/cc90.hex \
        >libfprint/drivers/gxfp5120/config-frame.inc

      python3 ${gxfp5120Src}/driver/patch_meson.py .
      substituteInPlace meson.build \
        --replace-fail \
          "'gxfp5120': { 'spi': true, 'helper': ['udev', 'openssl'], 'optional': true }," \
          "'gxfp5120': { 'spi': true, 'helper': ['udev', 'openssl'], 'optional': not have_spi },"
      substituteInPlace libfprint/meson.build \
        --replace-fail \
          "'drivers/gxfp5120/gxfp5120-proto.c'," \
          "'drivers/gxfp5120/gxfp5120-proto.c', 'drivers/gxfp5120/gxfp5120-calib.c',"

      patch -p1 <${./portatilo-oem.patch}
    '';

  meta = (old.meta or { }) // {
    description = "libfprint with the Goodix GXFP5120 SPI driver and OEM chip-2504 OTP calibration";
  };
})
