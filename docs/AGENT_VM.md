# Shared agent VM & Android emulator (`agent-vm`)

`agent-vm` brokers exclusive/shared leases to one transient NixOS libvirt VM or one headless KVM-backed AOSP API 35 emulator on `serverone` (never both at once; FIFO queue). Guests have public IPv4 egress only (no host, LAN, tailnet, or IPv6 access). Writable state lives on `ssd_pool/agent-vm` (disposable, excluded from snapshots/dedup; never snapshot it manually) and is wiped on reset, last release, expiry, or broker restart.

## Android usage (from T3 Code)

```sh
export AGENT_VM_PROFILE=android-acceptance
agent-vm --android request && agent-vm --android wait --timeout 180
eval "$(agent-vm --android adb-env)"
adb install ./app.apk && ./gradlew connectedDebugAndroidTest
agent-vm --android release
unset ADB_SERVER_SOCKET ANDROID_ADB_SERVER_PORT ANDROID_SERIAL
```

For Appium (UiAutomator2), set `appium:udid=$ANDROID_SERIAL` and numeric `appium:adbPort=$ANDROID_ADB_SERVER_PORT`. Rerun `adb-env` after `reset`. Do not use ADB reverse forwarding to expose sensitive T3 services to an untrusted app.

## Host build & maintenance (on `serverone` / KVM builder)

```sh
nix build --no-link .#agent-vm .#agent-vm.tests.broker \
  .#nixosConfigurations.serverone.config.system.build.agentVMImage \
  .#nixosConfigurations.serverone.config.system.build.agentAndroidSdk

# Fault inspection / maintenance pause
journalctl -u agent-vm -u agent-vm-storage -u agent-android -u libvirtd
sudo systemctl stop agent-vm.socket agent-vm.service
```
