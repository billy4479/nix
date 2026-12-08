{
  config,
  lib,
  pkgs,
  ...
}:
{
  # This fixes chrooting to reinstall the system, as otherwise we fail to set smb passwords
  system.activationScripts.makeSambaLock = {
    deps = [ "specialfs" ];
    text = # sh
      ''
        ${pkgs.coreutils}/bin/mkdir -p /run/lock/samba
      '';
  };
  services.samba = {
    enable = true;
    openFirewall = false;

    settings = {
      global = {
        "hosts allow" = "192.168.2.0/24 100.64.0.0/10";
        "hosts deny" = "0.0.0.0/0";
        "server min protocol" = "SMB3_00";
        "server signing" = "mandatory";

        "disable netbios" = "yes";
      };

      "nas-hdd" = {
        "path" = "/mnt/HDD/generic";
        "browsable" = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "create mask" = "0660";
        "directory mask" = "0770";
        "valid users" = "@family";
      };

      "nas-ssd" = {
        "path" = "/mnt/SSD/generic";
        "browsable" = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "create mask" = "0660";
        "directory mask" = "0770";
        "valid users" = "@family";
      };

      "nas-timemachine" = {
        "path" = "/mnt/HDD/timemachine";
        "browsable" = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "create mask" = "0660";
        "directory mask" = "0770";
        "valid users" = "@family";

        "fruit:aapl" = "yes";
        "fruit:time machine" = "yes";
        "vfs objects" = "catia fruit streams_xattr";
      };
    };
  };

  services.samba-wsdd = {
    enable = true;
    openFirewall = false;
  };

  # Scope SMB (TCP 445; netbios is disabled) and WSDD discovery (TCP 5357,
  # UDP 3702) to the LAN interface. tailscale0 is already a trusted interface
  # in firewall.nix and also allowed by Samba's hosts allow.
  networking.firewall.interfaces.enp2s0 = {
    allowedTCPPorts = [
      445
      5357
    ];
    allowedUDPPorts = [ 3702 ];
  };

  sops.secrets = {
    "smbpasswd/billy" = { };
    "smbpasswd/luke" = { };
    "smbpasswd/barbara" = { };
    "smbpasswd/edo" = { };
  };

  # Automatic smbpasswd
  system.activationScripts.smbpasswd.text =
    lib.concatMapStringsSep "\n"
      (
        user:
        let
          passwordFile = config.sops.secrets."smbpasswd/${user}".path;
        in
        ''
          { cat '${passwordFile}'; echo ""; cat '${passwordFile}'; echo ""; } \
                      | "${pkgs.samba}/bin/smbpasswd" -s -a '${user}'  
        ''
      )
      [
        "billy"
        "luke"
        "edo"
        "barbara"
      ];
}
