# Move serverone cache volumes to the root SSD

Run the cutover from a separate SSH session as the operator. T3 Code stops
during the move. The mount paths stay the same, and the original datasets
and their snapshots remain on their source pools.

## Prepare while services are running

From the updated checkout on serverone, use Bash to save the source-to-target
mapping and stage the generation. Keep the work directory for rollback.

```bash
set -euo pipefail
work=$(mktemp -d "$HOME/serverone-cache.XXXXXX")
printf '%s\n' "$work"
nix eval --json .#nixosConfigurations.serverone.config.polpetta.volumeDatasetPlan \
  | jq -r '.[] | select(.isCache) | [.path, .dataset] | @tsv' > "$work/targets"
while IFS=$'\t' read -r path target; do
  source=$(findmnt -nro SOURCE --mountpoint "$path")
  case "$source:$target" in
    ssd_pool/apps/*:zroot/cache-*|hdd_pool/apps/*:zroot/cache-*) ;;
    *) printf 'Unexpected mapping for %s: %s -> %s\n' "$path" "$source" "$target" >&2; exit 1 ;;
  esac
  printf '%s\t%s\t%s\n' "$path" "$source" "$target"
done < "$work/targets" > "$work/volumes"
test "$(wc -l < "$work/volumes")" -eq 11
cat "$work/volumes"
zfs list -o name,avail zroot
readlink -f /run/current-system > "$work/rollback"
stage-serverone
readlink -f "$HOME/.local/state/serverone-deploy/result" > "$work/next"
```

Confirm that the target datasets are absent and that the root pool has room
for the caches to grow. Every destination starts empty. T3 Code seeds its
runtime closure into the new private Nix store on startup. Rebuild any
additional environments on first use. Immich downloads models when needed,
and BIND initializes DNSSEC validation from its built-in trust anchor.

## Move the volumes and switch

Stop the snapshot, certbot renewal and T3 Code maintenance timers, then stop
their in-flight jobs and the containers. Confirm that there are no active
container services or other writers to the listed volumes.

```bash
sudo -v
jobs=(zfs-snapshot-{frequent,hourly,daily,weekly,monthly} certbot-renew t3code-nix-gc)
sudo systemctl stop "${jobs[@]/%/.timer}"
sudo systemctl stop "${jobs[@]/%/.service}" all-containers.target
systemctl list-units --type=service --state=active,activating,deactivating 'nerdctl-*'
```

Create the empty destination datasets without mounting them.

```bash
while IFS=$'\t' read -r path source target; do
  test "$(findmnt -nro SOURCE --mountpoint "$path")" = "$source"
  sudo zfs create -u -o "mountpoint=$path" -o canmount=noauto \
    -o acltype=posix -o xattr=sa -o com.sun:auto-snapshot=false "$target"
done < "$work/volumes"
```

Switch the mounts while the writers are stopped, then activate the staged
generation. Stop on any failure and check the mounts before continuing.

```bash
while IFS=$'\t' read -r path source target; do
  sudo zfs unmount "$source"
  sudo zfs set canmount=noauto "$source"
  sudo zfs mount "$target"
  sudo zfs set canmount=on "$target"
  test "$(findmnt -nro SOURCE --mountpoint "$path")" = "$target"
done < "$work/volumes"
sudo "$(cat "$work/next")/bin/switch-to-configuration" switch
sudo systemctl start all-containers.target "${jobs[@]/%/.timer}"
systemctl --failed
```

Verify DNS, Immich model access and T3 Code startup. Check the first automatic
snapshot job, which verifies the new mount sources. The old datasets still use
space on their original pools. After you accept the move, review those datasets
and their existing snapshots separately before removing them.

To roll back, stop the same writers and timers again. For each switched row,
unmount the target, set its `canmount=noauto`, re-enable `canmount=on` on
the source, and mount the source if needed. Verify each original mount with
`findmnt` before switching to the generation recorded in `$work/rollback`.
Restart the containers and timers. Writes made after the cutover remain on
the target datasets and can be recovered separately.
