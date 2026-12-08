# Portatilo Fingerprint Reader (`GXFP5120`)

Research scripts and probes for the Goodix `GXFP5120` SPI fingerprint reader on `portatilo` (HUAWEI `BOD-WXX9`, Intel Core i5-1135G7).

## Hardware and Status

- **Device:** ACPI `\_SB_.PC00.SPI1.FPNT`, sysfs `spi-GXFP5120:00` on `spi1` (PCI `0000:00:1e.3`), 10 MHz SPI mode 0, GPIO interrupt line 279 (`INT34C5:00` / `/dev/gpiochip0`).
- **Firmware / Die:** MCU firmware `GF_ITE_EC_20066`, OEM chip ID `2504`.
- **Working:** One-shot Linux PSK provisioning succeeded (root-only key at `/var/lib/fingerprint-gxfp5120.psk`), TLS 1.2 PSK handshakes verify with mbed TLS, and `C0` image frames pass pixel CRC-32/MPEG-2.
- **Not ready:** Captures arrive in unauthenticated `C0` frames rather than TLS records, and neither gradient nor community FAST/BRIEF matchers separate repositioned fingers yet. The sensor remains unbound, with no fprintd/PAM integration.

## Safety Rules

- **Do not reprovision the sensor.** The original Windows key was not recovered, so there is no rollback. Preserve `/var/lib/fingerprint-gxfp5120.psk`.
- **Never target `spi0.0`.** PCI `0000:00:1f.5` (`spi0.0`) is the system SPI-NOR flash. Always bind and target only `spi-GXFP5120:00` on `spi1`.
- **Do not drive GPIO line 0.** Its role is unconfirmed and the pad is locked in a native function (`CORE_VID_0`).
- **Never commit raw dumps or secrets.** Keep ACPI tables, raw SPI captures, key hashes, PSKs, and probe archives out of Git and the Nix store.

## Directory Index

- `acpi-resources/`: Fixed-path kernel helper that confirmed SPI and GPIO `_CRS` resources without SPI transfers.
- `version-probe/`: Read-only `0xa8` firmware version probe.
- `readback-probe/`: Key-hash/wrapper readback, TLS verification, chip ID/OTP calibration, and capture/matching diagnostics. See [readback-probe/README.md](readback-probe/README.md).
- `provision-probe/`: One-shot Linux PSK provisioning probe (already executed; do not rerun).
- `spi/`: Shared SPI/ITE transport and runner helpers.
- `collect-passive.sh`: Read-only ACPI/SPI/GPIO diagnostic collector (excludes `MSDM`).
- `emulate.py`, `machine.py`, `upload.py`, `verify.py`, `verify_upload.py`: Offline Unicorn emulation tests for Windows `gfspi.dll` 1.1.17.140.

## History

Full reverse-engineering traces, DLL RVAs, and experiment logs (formerly `docs/FINGERPRINT.md`, `docs/FINGERPRINT-HARDWARE.md`, `docs/FINGERPRINT-OEM-CAPTURE.md`, and `docs/FINGERPRINT-UPLOAD.md`) are preserved in git history.
