{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (import ./snapshot-policy.nix) datasets;
  activeVolumes = lib.filterAttrs (_: spec: !spec.existing) config.polpetta.volumeDatasetPlan;
  cacheMounts = lib.filterAttrs (_: spec: spec.isCache) activeVolumes;
  pgDataset = config.polpetta.volumeDatasetPlan."/mnt/SSD/apps/postgresql/18".dataset;
  torrentDataset = config.polpetta.volumeDatasetPlan."/mnt/HDD/torrent".dataset;
  nonPgVolumeDatasets = lib.unique (
    lib.filter (dataset: dataset != pgDataset) (
      map (spec: spec.dataset) (lib.attrValues config.polpetta.volumeDatasetPlan)
    )
  );
  disableZil = lib.concatMapStringsSep "\n" (
    dataset: "tune ${lib.escapeShellArg dataset} sync disabled"
  ) nonPgVolumeDatasets;
  intervals = [
    "frequent"
    "hourly"
    "daily"
    "weekly"
    "monthly"
  ];
  zfs = lib.getExe' config.boot.zfs.package "zfs";
  findmnt = lib.getExe' pkgs.util-linux "findmnt";
  snapshotProperty = "com.sun:auto-snapshot";
  checkMounts = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      path:
      { dataset, ... }:
      # sh
      ''
        if ! source=$(${findmnt} -nro SOURCE --mountpoint ${lib.escapeShellArg path}) \
          || [ "$source" != ${lib.escapeShellArg dataset} ]; then
          echo "Expected ${dataset} mounted at ${path}; complete the snapshot policy migration first" >&2
          exit 1
        fi
      ''
    ) cacheMounts
  );
  applyPolicy =
    lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        dataset: enabled: "enforce ${lib.escapeShellArg dataset} ${lib.boolToString enabled}"
      ) datasets
    )
    + "\n"
    + lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        _:
        { dataset, isCache, ... }:
        let
          name = lib.escapeShellArg dataset;
        in
        ''
          if ${zfs} list -H -o name ${name} >/dev/null 2>&1; then
            enforce ${name} ${lib.boolToString (!isCache)}
          fi
        ''
      ) activeVolumes
    );
in
{
  # Reconcile the live properties even on existing pools where Disko's create
  # options are not reapplied. Fail before taking a parent snapshot if an
  # excluded path is still on the parent rather than on its own dataset.
  systemd.services =
    lib.genAttrs (map (interval: "zfs-snapshot-${interval}") intervals) (
      unit:
      let
        interval = lib.removePrefix "zfs-snapshot-" unit;
      in
      {
        after = [ "zfs-mount.service" ];
        preStart = # sh
          ''
            set -eu
            ${checkMounts}

            enforce() {
              local dataset="$1" expected="$2" actual override
              actual=$(${zfs} get -Hp -o value ${snapshotProperty} "$dataset")
              if [ "$actual" != "$expected" ]; then
                ${zfs} set ${snapshotProperty}="$expected" "$dataset"
              fi
              # zfstools checks the per-interval override before the base property.
              override=$(${zfs} get -Hp -o value ${snapshotProperty}:${interval} "$dataset")
              if [ "$override" != - ] && [ "$override" != "$expected" ]; then
                ${zfs} set ${snapshotProperty}:${interval}="$expected" "$dataset"
              fi
            }

            ${applyPolicy}
          '';
      }
    )
    // {
      # Align ZFS recordsize with workload IO patterns (16K for PostgreSQL 8K
      # pages, 1M for large sequential media files) and disable ZIL sync on
      # non-PostgreSQL container volumes to reduce write amplification.
      # Changes apply to newly written blocks without disturbing existing data.
      zfs-dataset-tuning = {
        description = "Apply workload-specific ZFS dataset tuning";
        wantedBy = [ "multi-user.target" ];
        after = [ "zfs-mount.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = # sh
          ''
            set -eu

            tune() {
              local dataset="$1" prop="$2" expected="$3" actual
              if ! ${zfs} list -H -o name "$dataset" >/dev/null 2>&1; then
                return 0
              fi
              actual=$(${zfs} get -Hp -o value "$prop" "$dataset")
              if [ "$actual" != "$expected" ]; then
                ${zfs} set "$prop=$expected" "$dataset"
              fi
            }

            tune ${lib.escapeShellArg pgDataset} recordsize 16384
            tune ${lib.escapeShellArg pgDataset} logbias throughput
            tune ${lib.escapeShellArg pgDataset} sync standard
            tune ${lib.escapeShellArg torrentDataset} recordsize 1048576
            ${disableZil}
          '';
      };
    };

  # Cap the ZFS ARC at half of RAM (~16 GiB). Unbounded, the ARC climbs to
  # c_max (~30 GiB) and `free` reports the box as out of memory even though
  # the ARC shrinks under pressure. Services + kernel need ~13 GiB baseline
  # and nightly nix builds spike a further ~7 GiB, so leave that headroom.
  boot.kernelParams = [
    "zfs.zfs_arc_max=${toString (16 * 1024 * 1024 * 1024)}"
  ];

  boot.zfs = {
    forceImportRoot = false;

    # https://github.com/nix-community/disko/issues/581#issuecomment-2260602290
    extraPools = [
      "hdd_pool"
      "ssd_pool"
    ];
  };

  services = {
    zfs = {
      autoScrub = {
        enable = true;
        pools = [
          "hdd_pool"
          "ssd_pool"
          "zroot"
        ];

        interval = "monthly";
      };

      trim.enable = true;

      autoSnapshot = {
        enable = true;
        flags = "-k -p --utc";

        frequent = 4;
        hourly = 24;
        daily = 7;
        weekly = 4;
        monthly = 12;
      };
    };
  };
}
