# SOPS keys and recovery

## What protects a secret

SOPS generates a random 256-bit data key for each file and uses it to encrypt
the values with AES-256-GCM. It then stores an encrypted copy of that data key
for each recipient in the file metadata. With ordinary recipient rules, any
one recipient can unlock the whole file. A hybrid age recipient protects the
data key using X25519 and ML-KEM-768. A classical recipient on the same SOPS
file still offers a classical route to the data key.
[SOPS encryption format](https://getsops.io/docs/reference/) ·
[age recipients](https://github.com/FiloSottile/age/blob/main/doc/age.1.ronn)

The [shared NixOS module](../system/modules/secrets.nix) loads a dedicated age
identity file and also imports the machine's Ed25519 SSH host key as a
classical age identity. An imported identity can decrypt a particular file
only if it matches a recipient in that file. Inspect the encrypted files'
`sops` metadata and the creation rules in `.sops.yaml` before deciding how
weak the current setup is. The Nix config alone cannot tell you who can
decrypt each file. Ordinary age recipients start with `age1`, and the hybrid
recipients start with `age1pq1`.
[sops-nix key configuration](https://github.com/Mic92/sops-nix#readme)

## Recommended setup

- Give each machine its own dedicated hybrid age identity. Encrypt each
  machine's file to that machine and to one offline recovery recipient.
  Keep each machine key root-owned, mode `0400`, and on persistent storage
  available at boot. Remove SSH host-key imports after all affected files have
  migrated. This gives SSH and secret decryption separate key lifecycles.
- Keep the recovery private identity on encrypted offline storage with a
  separate backup. Test restoring it. Keep fleet-wide credentials and
  human-only secrets out of the host files. If you edit frequently, add a
  dedicated editor identity on your trusted workstation only to the files
  it needs. Each added recipient has full access to its file.
- Give services narrowly scoped credentials and limit which users can read
  the decrypted files under `/run/secrets`. A machine that boots unattended
  can decrypt its own files. Root on that machine can therefore read those
  secrets. Separating files and credentials limits how far a compromise spreads.

## Migrate one machine at a time

1. **Inventory.** Record the recipient types per file and identify any
   recipient that spans several hosts. Check the actual file metadata as well
   as `.sops.yaml`. Creation rules control future writes, while file
   metadata determines who can open an existing revision. Check the runtime
   permissions on critical secrets and confirm that you can recover from a
   lost host key using an independent identity.
2. **Test with dummy data.** The current flake evaluates to SOPS 3.13.3 and
   age 1.3.2 on serverone. A dummy migration with those CLI versions verified
   that both new hybrid identities could decrypt and that the old classical
   identity could no longer decrypt. SOPS added hybrid age support in 3.12. Generate
   disposable identities with `age-keygen -pq -o <new-key-file>`. Use
   `age-keygen -y <key-file>` to obtain the public recipient. Test a
   hybrid-only fixture with both the editor CLI and the actual
   `sops-nix` activation package. Verify each intended identity separately
   and check that a classical identity alone fails. This matters because
   the activation helper has its own dependencies.
   [SOPS 3.12 changelog](https://github.com/getsops/sops/blob/main/CHANGELOG.md#3120)
3. **Stage a pilot.** Pick a host with reliable console access. Generate its
   new key locally under a restrictive umask and stage it alongside the
   current identity using a separate root-only path. Keep a working old
   configuration and recovery key for rollback. Prepare the host's effective
   `sops.age.keyFile` and the secrets input revision together. Check that the
   key is available to the early activation path, including any secrets with
   `neededForUsers`.
4. **Replace recipients and rotate the file key.** In the secrets checkout,
   edit the pilot file's creation rule to list the new hybrid recipients.
   With an identity that can decrypt the old revision and an authorized new
   identity available, run `sops updatekeys <host-file>` and then
   `sops rotate --in-place <host-file>`. The first replaces the recipients.
   The second changes the AES data key. Verify the resulting metadata and
   test decryption with the host and recovery identities independently using
   `sops decrypt <host-file> >/dev/null` with only the intended test identity
   available. Deploy and verify a reboot before repeating on the next host.
   [SOPS key management](https://getsops.io/docs/usage/key-management/)
5. **Replace exposed or long-lived credentials.** Git history, old Nix
   generations and backups may retain classical ciphertext. Changing its
   recipients or file key today cannot change those copies. Prioritize
   replacing high-privilege tokens, long-lived passwords and private keys
   where an older value might still work. Save each replacement only after
   the new recipient policy is active. Where the issuing service allows it,
   verify the new credential before revoking the old one.
6. **Retire old access.** Remove the SSH-derived decryption configuration
   after the final host cutover. Keep any legacy dedicated identities needed
   for rollback offline until the rollback window closes. Recheck that each
   machine file lists only its intended recipients and that services can
   read only their own runtime credentials.
