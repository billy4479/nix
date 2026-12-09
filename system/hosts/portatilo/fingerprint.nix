{ pkgs, ... }:
let
  fprintd = pkgs.fprintd.override {
    libfprint = pkgs.libfprint-gxfp5120;
  };
in
{
  services.fprintd = {
    enable = true;
    package = fprintd;
  };

  # noctalia-pam-helper authenticates passwords via the "login" PAM service with
  # a 30 s timeout; pam_fprintd blocks it waiting for a finger and times out.
  # Noctalia handles lockscreen fingerprint auth natively over D-Bus instead.
  security.pam.services.login.fprintAuth = false;

  # Bind spidev exclusively to the Goodix GXFP5120 sensor on spi1 (never spi0.0).
  # Upstream libfprint generates ENV{MODALIAS}=="acpi:GXFP5120:" without a
  # wildcard, which misses portatilo's "acpi:GXFP5120:GXFP5120:" modalias.
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="spi", KERNEL=="spi-GXFP5120:00", ENV{MODALIAS}=="acpi:GXFP5120:*", RUN{builtin}+="kmod load spidev", RUN+="${pkgs.runtimeShell} -c 'test -d %S%p/spidev || { echo spidev > %S%p/driver_override && echo %k > %S%p/subsystem/drivers/spidev/bind; }'"
  '';

  systemd.services.fprintd = {
    environment = {
      GXFP5120_PSK = "/var/lib/fingerprint-gxfp5120.psk";
      GXFP5120_GPIOCHIP = "/dev/gpiochip0";
      GXFP5120_GPIO_LINE = "279";
      GXFP5120_LIVEFDT = "0";
      G_MESSAGES_DEBUG = "libfprint libfprint-gxfp5120";
    };
    serviceConfig = {
      DeviceAllow = [ "/dev/gpiochip0 rw" ];
      StateDirectory = [
        "fprint"
        "gxfp5120"
      ];
    };
  };
}
