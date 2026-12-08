# Noctalia Greeter

Niri hosts use `greetd` + Noctalia Greeter from Nixpkgs ([`system/modules/noctalia-greeter.nix`](../system/modules/noctalia-greeter.nix), [`system/modules/autologin.nix`](../system/modules/autologin.nix)); KDE/Qtile keep SDDM.

- **`computerone`:** shows the greeter at boot. Monitor layout is shared with Niri via [`system/hosts/computerone/monitors.nix`](../system/hosts/computerone/monitors.nix).
- **`portatilo`:** autologins `billy` into Niri at boot; shows the greeter after logout.

## Optional appearance sync

In **Noctalia Settings -> Security -> Noctalia Greeter -> Sync Now**, authorize and log out to sync wallpaper/palette/fonts. Fonts must be installed system-wide (not user-only). For passwordless sync, add `billy` to `services.displayManager.noctalia-greeter.passwordlessSyncUsers`.

If the greeter fails to start, switch to TTY2 (`Ctrl+Alt+F2`) and check `journalctl -u greetd`.
