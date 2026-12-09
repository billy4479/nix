{
  config,
  lib,
  modulesPath,
  pkgs,
  ...
}:
let
  activate-system =
    pkgs.writeScriptBin "activate-system"
      # sh
      ''
        #!/bin/sh
        sudo nix-env -p /nix/var/nix/profiles/system --set "$1" && sudo /nix/var/nix/profiles/system/bin/switch-to-configuration switch
      '';

  # Keep only the kernel modules this QEMU guest actually loads instead of the
  # full ~138 MiB nixpkgs kernel modules tree (GPU/Wi-Fi/sound/RAID/etc.).
  # Built with makeModulesClosure from the cached kernel, so no kernel rebuild.
  fullModules = lib.getOutput "modules" config.boot.kernelPackages.kernel;
  shrunkModulesRaw = pkgs.makeModulesClosure {
    kernel = fullModules;
    firmware = config.hardware.firmware;
    allowMissing = true;
    rootModules =
      config.boot.initrd.availableKernelModules
      ++ config.boot.initrd.kernelModules
      ++ config.boot.kernelModules
      ++ [
        # Root/boot filesystems
        "ext4"
        "vfat"
        "nls_cp437"
        "nls_iso8859_1"
        "efivarfs"
        "autofs4"
        "loop"

        # QEMU/virtio devices
        "virtio_net"
        "virtio_blk"
        "virtio_pci"
        "virtio_rng"
        "virtio_console"
        "virtio_balloon"
        "virtio_gpu"
        "qemu_fw_cfg"
        "bochs"
        "i2c_piix4"
        "rtc_cmos"
        "tiny_power_button"
        "button"
        "evdev"

        # Networking, WireGuard, firewall/NAT, TCP MSS clamping, zram
        "wireguard"
        "af_packet"
        "sch_fq_codel"
        "tls"
        "nf_tables"
        "nft_compat"
        "nft_chain_nat"
        "nf_conntrack"
        "nf_nat"
        "ip_tables"
        "iptable_filter"
        "iptable_nat"
        "iptable_mangle"
        "ip6_tables"
        "ip6table_filter"
        "xt_nat"
        "xt_conntrack"
        "xt_tcpudp"
        "xt_TCPMSS"
        "xt_pkttype"
        "ipt_rpfilter"
        "ip6t_rpfilter"
        "zram"
        "lz4_compress"
        "lz4hc_compress"
        "zstd"

        # CPU crypto acceleration
        "aesni_intel"
        "ghash_clmulni_intel"
        "polyval_clmulni"
      ];
  };
  # Copy only lib/modules (dropping insmod-list, which references shrunkModulesRaw)
  # and preserve modules.{order,builtin,builtin.modinfo} so initrd's second
  # makeModulesClosure pass and runtime modprobe have the builtin metadata.
  shrunkModules =
    pkgs.runCommand "${fullModules.name}-shrunk" { } # sh
      ''
        mkdir -p $out/lib
        cp -a ${shrunkModulesRaw}/lib/modules $out/lib/modules
        chmod -R u+w $out
        version=$(cd ${fullModules}/lib/modules && ls -d *)
        for f in modules.order modules.builtin modules.builtin.modinfo; do
          cp ${fullModules}/lib/modules/"$version"/"$f" $out/lib/modules/"$version"/"$f"
        done
      '';
in
{
  imports = [
    (modulesPath + "/profiles/minimal.nix")
  ];

  time.timeZone = "Europe/Rome";
  i18n = {
    defaultLocale = "C.UTF-8";
    supportedLocales = [ "C.UTF-8/UTF-8" ];
  };
  console.enable = false;

  environment.systemPackages = [ activate-system ];
  # Keep only basic CLI tools that are already in the closure (using coreutils
  # instead of the 12.6 MiB coreutils-full duplicate).
  environment.corePackages = lib.mkForce (
    with pkgs;
    [
      bashInteractive
      coreutils
      curl
      findutils
      getent
      gnugrep
      gnused
      procps
      su
      util-linux
      stdenv.cc.libc
    ]
  );

  # Replace NetworkManager + ModemManager + wpa_supplicant + polkit with
  # systemd-networkd and systemd-resolved (both already part of systemd).
  # Keep wireguard-wg0.service (not networkd netdev) so edge-forwarding,
  # prometheus-node-exporter, and sops restartUnits keep working as expected.
  networking = {
    useNetworkd = true;
    useDHCP = true;
    wireguard.useNetworkd = false;
  };
  services.resolved.enable = true;

  # vps-proxy decrypts sops secrets with age only, never GPG; clearing the
  # default RSA SSH key fallback stops sops-nix from pulling in gnupg + openldap.
  sops.gnupg.sshKeyPaths = [ ];

  # Reuse the system openssl instead of pulling in a second openssl major version
  # just for nginx's SNI passthrough.
  services.nginx.package = pkgs.nginx.override { openssl = pkgs.openssl; };

  # Replace the full kernel modules tree with the shrunk closure above, and
  # compress initrd tightly with xz.
  system.modulesTree = lib.mkForce [ shrunkModules ];
  boot = {
    bcache.enable = false;
    initrd.compressor = "xz";
    # Only mount ext4 (/) and vfat (/boot) on this QEMU guest; drop btrfs,
    # bcachefs, etc.
    supportedFilesystems = lib.mkForce [
      "ext4"
      "vfat"
    ];
  };
  services.lvm.enable = false;
  hardware.enableRedistributableFirmware = false;

  # Drop the 13 MiB PCI/USB vendor database (hwdb.bin) on this QEMU guest.
  environment.etc."udev/hwdb.bin".enable = lib.mkForce false;

  # Plain NixOS nix instead of Determinate Nix + nh + nixpkgs flake registry.
  # Keeps nix-daemon and nix-env working for `build-host-and-copy` and
  # `activate-system`, while reclaiming the 211 MiB nixpkgs source tree and
  # duplicate glibc/openssl/gcc/sqlite closure.
  nix = {
    channel.enable = false;
    registry = lib.mkForce { };
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 7d";
    };
    settings = (import ../../../flake/caches.nix { }) // {
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      auto-optimise-store = true;
      warn-dirty = false;
    };
  };

  system.tools = {
    nixos-generate-config.enable = false;
    nixos-install.enable = false;
    nixos-enter.enable = false;
    nixos-option.enable = false;
    nixos-rebuild.enable = false;
    nixos-version.enable = false;
  };

  programs = {
    less.enable = false;
    nano.enable = false;
    tmux = {
      enable = true;
      historyLimit = 10000;
      keyMode = "vi";
      shortcut = "b";
      extraConfig = # tmux
        ''
          set -g mouse on
        '';
    };
    bash.interactiveShellInit = # sh
      ''
        if [[ -n "$SSH_CONNECTION" && -z "$TMUX" && -t 0 ]]; then
          exec tmux new-session -A -s ssh
        fi
      '';
  };

  security.polkit.enable = false;
  fonts.fontconfig.enable = false;
  xdg.menus.enable = false;
}
