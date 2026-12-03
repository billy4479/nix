# T3 Code

Both packages target x86_64 Linux with glibc. The pnpm dependency fetch skips
optional native packages for other platforms.

## Web and CLI

This package builds the web client and Node.js server from source, without the
desktop app, Electron, or mobile workspaces. The executable is `t3`:

```sh
nix run .#t3code -- --no-browser --host 127.0.0.1 --port 3773
```

Node.js, Git and GitHub CLI are provided by the package. Provider executables
and other external tools come from the caller's `PATH`, so you can supply them
in your own wrapper. HTML rendering and server browser previews use Nix-packaged
Chromium. Set `T3CODE_PREVIEW_BROWSER_EXECUTABLE` in the server environment to
use a different Chromium executable or wrapper.

Run the web-server and native-terminal check with `nix build .#t3code.tests.web`.

## Desktop

```sh
nix run .#t3code-desktop
```

Install `t3code-desktop` for the T3 Code application-menu entry. The Linux
Electron app starts the same server and serves the same web assets as `t3code`.
Only the desktop shell and its dependencies are built separately. Updates are
managed by Nix, not the in-app updater.

Update both packages from the repository root with `./packages/update.sh t3code`.
