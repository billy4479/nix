# Portatilo Fingerprint Reader (`GXFP5120`)

Guarded diagnostic probe for the Goodix `GXFP5120` SPI fingerprint reader on `portatilo` (HUAWEI `BOD-WXX9`, Intel Core i5-1135G7).

## Hardware and Status

- **Device:** ACPI `\_SB_.PC00.SPI1.FPNT`, sysfs `spi-GXFP5120:00` on `spi1` (PCI `0000:00:1e.3`), 10 MHz SPI mode 0, GPIO interrupt line 279 (`INT34C5:00` / `/dev/gpiochip0`).
- **Firmware / Die:** MCU firmware `GF_ITE_EC_20066`, OEM chip ID `2504` (profile 12).
- **Working:**
  - One-shot Linux PSK provisioning succeeded (root-only 32-byte key at `/var/lib/fingerprint-gxfp5120.psk`).
  - OEM chip `2504` initialization (`0xA2` reset, `0x82` chip ID, `0xA6` 64-byte OTP read, `0x97` `SetDriverState(1)`, `0x70` idle, `0x98` `SetDac`, and 7-field OTP-calibrated `0x90` config including `otp[27]` `fdtOffset`) completes with `status=1`.
  - TLS 1.2 PSK handshakes (`TLS-PSK-WITH-AES-128-CBC-SHA256`) with ITE EC pacing (60 ms after `ServerHello`/`ChangeCipherSpec`/`Finished`, 100 ms before `ChangeCipherSpec`) and `0xD4` ACK + `0xAF` confirmation bring the MCU to `capture_mcu_tls=on` and `capture_mcu_tls_flag=set`.
  - Image captures (`0x20`) arrive as encrypted, authenticated TLS 1.2 `B0` application records (`outer:7749, tls:7749, version:3.3`) passing pixel CRC-32/MPEG-2 and producing crisp, non-clipped 80x61 ridge images (`dstd ~ 249`, `acy = -0.59`).
- **Next:**
  - Integrate into `libfprint` / `fprintd` with multi-stage enrollment (10 views) and PAM for `portatilo`.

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

Copy the built bundle to `portatilo` and run via the guarded wrapper:

```sh
cp -rL result ~/fingerprint-probe
sudo ~/fingerprint-probe/run.sh --preview
```

### Supported Flags

- `--preview`: Run the full OEM calibrated init + TLS 1.2 session, capture 1 touched + 1 untouched frame, and save private mode-`0600` 80x61 PGMs into the report archive.
- `--compare-configured`: Run the full OEM calibrated init + TLS 1.2 session and compare 8 alternating finger presses plus 1 untouched scan in memory (no pixels saved).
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
