# The Boolean values are for automatic snapshots, not manual snapshots.
{
  datasets = {
    zroot = false;
    "zroot/root" = false;
    "zroot/nix" = false;
    hdd_pool = false;
    "hdd_pool/apps" = true;
    "hdd_pool/generic" = true;
    "hdd_pool/timemachine" = true;
    "hdd_pool/torrent" = true;
    ssd_pool = false;
    "ssd_pool/agent-vm" = false;
    "ssd_pool/apps" = true;
    "ssd_pool/generic" = true;
    "ssd_pool/minecraft" = true;
    "ssd_pool/vm" = true;
  };

  mounts = {
    "/" = "zroot/root";
    "/mnt/HDD/apps" = "hdd_pool/apps";
    "/mnt/HDD/generic" = "hdd_pool/generic";
    "/mnt/HDD/timemachine" = "hdd_pool/timemachine";
    "/mnt/HDD/torrent" = "hdd_pool/torrent";
    "/mnt/SSD/apps" = "ssd_pool/apps";
    "/mnt/SSD/generic" = "ssd_pool/generic";
    "/mnt/SSD/minecraft" = "ssd_pool/minecraft";
    "/mnt/SSD/vm" = "ssd_pool/vm";
  };

  shared = {
    torrent = {
      path = "/mnt/HDD/torrent";
      dataset = "hdd_pool/torrent";
    };
    hdd-generic = {
      path = "/mnt/HDD/generic";
      dataset = "hdd_pool/generic";
    };
    minecraft = {
      path = "/mnt/SSD/minecraft";
      dataset = "ssd_pool/minecraft";
    };
    certificates = {
      path = "/mnt/SSD/apps/certbot/config";
    };
    workspaces = {
      path = "/mnt/SSD/apps/workspaces";
    };
    agent-config = {
      path = "/mnt/SSD/agent-config";
      dataset = "ssd_pool/agent-config";
    };
  };

  # The existing volumes have been migrated. No paths bypass enforcement.
  pending = [ ];
}
