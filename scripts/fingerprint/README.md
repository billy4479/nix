# Portatilo Fingerprint Reader (`GXFP5120`)

Guarded diagnostic probe for the Goodix `GXFP5120` SPI fingerprint reader on `portatilo` (HUAWEI `BOD-WXX9`, Intel Core i5-1135G7).

## Hardware and Status

- **Device:** ACPI `\_SB_.PC00.SPI1.FPNT`, sysfs `spi-GXFP5120:00` on `spi1` (PCI `0000:00:1e.3`), 10 MHz SPI mode 0, GPIO interrupt line 279 (`INT34C5:00` / `/dev/gpiochip0`).
- **Firmware / Die:** MCU firmware `GF_ITE_EC_20066`, OEM chip ID `2504` (profile 12).
- **Working:**
  - One-shot Linux PSK provisioning succeeded (root-only 32-byte key at `/var/lib/fingerprint-gxfp5120.psk`).
  - TLS 1.2 PSK handshakes (`TLS-PSK-WITH-AES-128-CBC-SHA256`) verify with mbed TLS.
  - Chip ID (`0x82`) and 64-byte OTP calibration block (`0xa6`) read cleanly; temperature redundancy and complemented CRC-8 DAC checks pass.
  - Image captures (`0x20`) arrive in `C0` frames that pass pixel CRC-32/MPEG-2.
- **Not ready:**
  - Captures arrive in unauthenticated `C0` frames rather than TLS `B0` records (after TLS Finished, the MCU still reports its connected bit off and TLS flag clear).
  - Unconfigured captures do not separate repositioned fingers with either the gradient baseline or the community `gxfp5120-linux` FAST/BRIEF matcher (with or without untouched-frame background subtraction).
  - The sensor stays unbound with no fprintd/PAM integration.

## Where to Resume

1. **Test calibrated sensor configuration and OEM TLS fixes (`--compare-configured`):**
   Static inspection of `gfspi.dll` 1.1.17.140 (`ACPI\GXFP5120`, product 1 / ITE EC) found four concrete differences now implemented in the probe:
   - **ITE EC TLS pacing (`SendTLSPackage` `0x5ebbb`):** `gfspi.dll` sleeps 60 ms (not 15 ms) after `ServerHello`, `ChangeCipherSpec`, and `Finished` on ITE EC.
   - **Post-handshake `0xD4` ACK + `GetMcuState` loop (`_TlsInitAndHandShake` `0x2346f`):** `gfspi.dll` waits 20 ms after `Finished`, sends `0xD4` (`UnlockTls`) and waits for its `0xB0` ACK, polls `GetMcuState` (`0xAF`) up to 3 times for `isTlsConnected`, and re-sends `0xD4` if `isLocked` (`state[1] & 8`) stays set.
   - **Driver state notification (`SetDriverState` `0x5ec50`):** `gfspi.dll` sends `0x97` (`{1, 1}` on init, `{0, 1}` on remove) right after `GetFirmwareVersion`.
   - **7th OTP patch (`ChicagoHU_check_and_parse_otp` `0x02b59e`):** chip `2504` also patches register `0x0056` low byte (`profile[155] = fdtOffset + 4`) from `otp[27]` using 2-bit triple-modular redundancy.
   Build the bundle and run `sudo ~/fingerprint-probe/run.sh --compare-configured` on `portatilo` to test whether `capture_mcu_tls` turns `on` (enabling encrypted `B0` image frames) and whether the calibrated chip `2504` profile fixes same-finger vs different-finger separation.

## Safety Rules

- **Do not reprovision the sensor.** The original Windows key was not recovered, so there is no rollback. Preserve `/var/lib/fingerprint-gxfp5120.psk`.
- **Never target `spi0.0`.** PCI `0000:00:1f.5` (`spi0.0`) is the system SPI-NOR flash. Both `run.sh` and `spi/transport.c` refuse any device other than `spi-GXFP5120:00` on `spi1`.
- **Do not drive GPIO line 0.** Its role is unconfirmed and the pad is locked in a native function (`CORE_VID_0`).
- **Never commit raw dumps or secrets.** Keep ACPI tables, raw SPI logs, key hashes, PSKs, and `~/fingerprint-probe-report.*.tar.gz` archives out of Git and the Nix store.

## Build and Run

Build the checksum-manifested bundle (runs all offline C, mock-SPI, TLS, and runner tests):

```sh
nix build .#fingerprint-probe
```

Copy the built bundle to `portatilo` (its binary links against Nix store paths from `portatilo`'s package set, so build on `portatilo` or copy the closure first), then run via the guarded wrapper:

```sh
cp -rL result ~/fingerprint-probe
sudo ~/fingerprint-probe/run.sh --compare-configured
```

`run.sh` verifies `SHA256SUMS`, the exact booted kernel release/path, the reviewed DSDT hash, and an unbound sensor; it binds `spidev` temporarily, saves a mode-0600 report archive to `~/fingerprint-probe-report.*.tar.gz`, and restores the unbound state on exit.

### Supported Flags

- `--compare-configured`: Read chip ID + OTP, upload the calibrated `0x90` chip `2504` profile, verify TLS, and compare 8 alternating finger presses plus 1 untouched scan in memory (no pixels saved).
- `--compare`: Same 9-scan in-memory comparison without uploading configuration.
- `--capture-one`: Verify TLS and capture one diagnostic frame using GPIO 279 IRQ input (no pixels saved).
- `--verify-tls`: Verify the TLS 1.2 PSK handshake against `/var/lib/fingerprint-gxfp5120.psk`.
- `--calibration`: Verify chip ID `2504` and read OTP temperature/DAC calibration inputs.
- `--identify`: Read the 4-byte OEM chip ID register (`0x82`).
- `--check-clienthello`: Check firmware and request a TLS `ClientHello` (`0xd1`) without completing a handshake.
- `--check-hash`: Check firmware and read the stored key-wrapper SHA-256 (`BB020003`).
- *(no flag)*: Read firmware, key hash, and wrapped-key slot (`BB010003`).

## Layout

- `default.nix`: Derivation building the `fingerprint-probe` bundle and running offline checks.
- `run.sh`: Guarded sudo wrapper (kernel/DSDT/manifest checks, temporary `spidev` bind, private archive, cleanup trap).
- `spi/`: Guarded `spidev` transport and fixed ITE/Goodix command allowlist (`queries.*`, `transport.*`).
- `probe/`: Probe CLI, protocol parser, TLS/capture/comparison session, OTP configuration builder, image integrity checks, and offline test suite.

## History

Completed one-shot bring-up tools (`acpi-resources/`, `version-probe/`, `provision-probe/`, `collect-passive.sh`, offline `gfspi.dll` key-upload Unicorn tests) and full reverse-engineering logs are preserved in git history.
