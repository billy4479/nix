# `serverone` snapshot policy

Persistent container volumes get one ZFS dataset per host path on `serverone`. Mark rebuildable volumes with `isCache = true` (placed on `zroot/cache-*` and excluded from snapshots); `privateNixStore` is a cache by default. Reference shared datasets declared in [`snapshot-policy.nix`](../system/hosts/serverone/snapshot-policy.nix) via `sharedDataset` (cannot set `isCache`).

Nix derives dataset names and rejects collisions/overlaps. Inspect the resolved dataset plan:

```sh
nix eval --json .#nixosConfigurations.serverone.config.polpetta.volumeDatasetPlan | jq
```

Same-pool snapshots are crash-recovery points, not backups. Retention is configured in `snapshot-policy.nix`.

Container volume datasets run with `sync=disabled` (disabling ZIL sync flushes to reduce SSD write amplification), except `ssd_pool/apps/postgresql-18`, which keeps `sync=standard`. This is enforced by `zfs-dataset-tuning.service` and applied at creation time by `provision-container-dataset.sh`.

## Migrating an existing populated path to a new dataset

Before activating a generation that expects a new dedicated dataset for an already-populated host path (run as root over SSH, not from T3 Code):

1. Stop affected consumers and pause `zfs-snapshot-*` timers.
2. Create the dataset from the plan with a temporary mountpoint (`acltype=posix`, `xattr=sa`, `com.sun:auto-snapshot=true|false`) and copy contents with `rsync -aHAXS --numeric-ids`.
3. Verify the copy, remove the original contents from the parent dataset (never mount over a populated directory or leave a renamed copy under `apps`), then set the final `mountpoint` and verify with `findmnt --mountpoint <path>`.
4. Switch NixOS, restart consumers, and resume timers.
