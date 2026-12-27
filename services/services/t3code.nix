{
  config,
  domain,
  flakeInputs,
  lib,
  options,
  pkgs,
  ...
}:
let
  name = "t3code";
  id = 27;
  uid = 5021;
  baseDir = "/mnt/SSD/apps/t3code";
  home = "/home/t3";
  hasContainers = (options.polpetta or { }) ? containers;
  atticEnabled = hasContainers && (config.polpetta.atticPush.enable or false);
  preview = config.polpetta.generated.agentPreview;
  extensions = import ../pi/extensions { inherit pkgs; };
  installCodexDirenv = import ../codex/setup.nix { inherit pkgs; };
  development = import ../agent-runtime/development.nix { inherit pkgs flakeInputs; };
  direnv = import ../pi/direnv.nix { inherit pkgs; };
  skills = import ../agent-runtime/t3-skills.nix {
    inherit pkgs home;
    machine = "serverone";
    shared = "/agent-config";
  };
  agentUpWeb = config.polpetta.services.agent-up.web;
  agentUpBackend = "http://10.0.1.${toString config.polpetta.services.agent-up.container.id}:${toString agentUpWeb.port}";
  waReaderBackend = "http://10.0.1.${toString config.polpetta.services.wa-reader.container.id}:${toString config.polpetta.services.wa-reader.web.port}";
  speechBackend = "http://10.0.1.${toString config.polpetta.services.speech.container.id}:${toString config.polpetta.services.speech.web.port}";
  waReaderCli =
    pkgs.writeShellScriptBin "wa-reader" # sh
      ''
        exec ${lib.getExe' pkgs.wa-reader "wa-reader"} "$@"
      '';
  agentUp =
    pkgs.writeShellScriptBin "agent-up" # sh
      ''
        set -eu
        # Upload over the container bridge, but print the admin HTTPS URL.
        if [ "''${AGENTUP_URL:-}" != "https://agent-up.${domain}" ]; then
          exec ${lib.getExe pkgs.agent-up} "$@"
        fi
        url=$(AGENTUP_URL=${agentUpBackend} ${lib.getExe pkgs.agent-up} "$@")
        printf '%s\n' "https://agent-up.${domain}''${url#${agentUpBackend}}"
      '';
  entrypoint =
    pkgs.writeShellScript "t3code-entrypoint" # sh
      ''
        set -eu
        test -f /agent-config/instructions/AGENTS.md
        test -d /agent-config/skills
        mkdir -p /tmp/opencode
        ${pkgs.python3}/bin/python3 ${../pi/setup.py} --home "$HOME" --extensions ${extensions}
        ${installCodexDirenv}
        ${skills.publisher}
        ${skills.publisher} --watch &
        children=("$!")
        ${lib.optionalString preview.enable ''
          /bin/agent-preview serve --hostname ${lib.escapeShellArg preview.hostname} \
            --listen-address ${preview.address} --max-leases ${toString preview.maxLeases} &
          children+=("$!")
        ''}
        /bin/t3 "$@" &
        children+=("$!")
        cleanup() {
          kill "''${children[@]}" 2>/dev/null || true
          wait "''${children[@]}" 2>/dev/null || true
        }
        trap cleanup EXIT
        trap 'exit 0' TERM INT
        wait -n "''${children[@]}" || exit "$?"
        exit 1
      '';
  runtime = pkgs.buildEnv {
    name = "t3code-container-runtime";
    paths =
      (with pkgs; [
        bashInteractive
        # procps and util-linux also provide kill/uptime. Resolve those
        # deliberately instead of allowing arbitrary buildEnv collisions.
        (lib.hiPrio coreutils)
        less
        openssh
        android-tools
        determinate-nix
        nh
        attic-client
        git
        t3code
      ])
      ++ import ../agent-runtime/t3-tools.nix { inherit pkgs; }
      ++ [
        (lib.hiPrio skills.opencode)
        direnv
        (lib.hiPrio agentUp)
        waReaderCli
        pkgs.agent-exec
        (pkgs.callPackage ../../packages/agent-vm { })
        development.chromium
        development.agentBrowser
        development.nvimFmt
        (pkgs.writeShellScriptBin "hostname" # sh
          ''
            echo t3code-container
          ''
        )
      ]
      ++ lib.optional preview.enable (pkgs.callPackage ../../packages/agent-preview { })
      ++ import ../agent-runtime/tools.nix { inherit pkgs; };
    pathsToLink = [
      "/bin"
      "/share"
    ];
  };
  sshConfig = pkgs.writeText "t3code-ssh-config" ''
    Host github.com
      User git
      IdentityFile ${home}/.ssh/id_ed25519
      IdentitiesOnly yes
      StrictHostKeyChecking yes
    Host computerone
      HostName 100.64.0.5
    Host portatilo
      HostName 100.64.0.6
    Host serverone
      HostName 10.0.1.1
    Host vps-proxy
      HostName external.${domain}
    Host win11-box
      HostName 100.64.0.12
    Host computerone portatilo serverone vps-proxy win11-box
      User billy
      IdentityFile ${home}/.ssh/id_ed25519
      IdentitiesOnly yes
      StrictHostKeyChecking accept-new
  '';
  files = pkgs.symlinkJoin {
    name = "t3code-container-config";
    paths = [
      (pkgs.writeTextDir "/etc/gitconfig" ''
        [safe]
          directory = *
      '')
      (pkgs.writeTextDir "/etc/ssh/ssh_known_hosts" ''
        github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
      '')
      (pkgs.writeTextDir "/etc/bashrc" # sh
        ''
          if [[ $- == *i* ]]; then
            eval "$(/bin/direnv hook bash)"
          fi
        ''
      )
      (pkgs.writeTextDir "/etc/profile" # sh
        ''
          if [ -n "''${BASH_VERSION:-}" ]; then . /etc/bashrc; fi
        ''
      )
      (pkgs.runCommand "t3code-fhs-links" { } # sh
        ''
          mkdir -p "$out/usr/bin" "$out/etc"
          ln -s /bin/env "$out/usr/bin/env"
          ln -s /etc/bashrc "$out/etc/bash.bashrc"
        ''
      )
    ];
  };
in
{
  sops.secrets = lib.mkIf hasContainers {
    # Keep the existing agent identity without changing the encrypted secret.
    openchamber-ssh-key = {
      owner = "container-${toString uid}";
      group = "containers";
      mode = "0400";
      restartUnits = [ "t3code.service" ];
    };
  };

  sops.templates."t3code-attic-config" = lib.mkIf atticEnabled {
    owner = "container-${toString uid}";
    group = "containers";
    mode = "0400";
    restartUnits = [ "t3code.service" ];
    content = ''
      default-server = "polpetta"

      [servers.polpetta]
      endpoint = "${config.polpetta.atticPush.endpoint}"
      token = "${config.sops.placeholder.attic-push-token}"
    '';
  };

  polpetta.services.t3code = {
    container = {
      inherit id uid;
      egress = {
        internet = true;
        tailnet = true;
      };
      workingDirectory = "/workspace";
      copyToRoot = [
        runtime
        files
      ];
      entrypoint = [ entrypoint ];
      hostNixDaemon = true;
      cmd = [
        "serve"
        "--host"
        "0.0.0.0"
        "--port"
        "3000"
        "--base-dir"
        "${home}/.t3"
      ];
      environment = {
        HOME = home;
        USER = "t3";
        SHELL = "/bin/bash";
        PATH = "/bin";
        XDG_CACHE_HOME = "${home}/.cache";
        GRADLE_USER_HOME = "${home}/.cache/gradle";
        NPM_CONFIG_CACHE = "${home}/.cache/npm";
        CARGO_HOME = "${home}/.cache/cargo";
        GOPATH = "${home}/.cache/go";
        XDG_CONFIG_HOME = "${home}/.config";
        XDG_DATA_HOME = "${home}/.local/share";
        XDG_STATE_HOME = "${home}/.local/state";
        PI_CODING_AGENT_DIR = "${home}/.pi/agent";
        T3CODE_PREVIEW_BROWSER_EXECUTABLE = "${lib.getExe development.chromium}";
        AGENTUP_URL = "https://agent-up.${domain}";
        WA_READER_URL = waReaderBackend;
        SPEECH_URL = speechBackend;
        SEARXNG_BASE_URL = "https://searxng.${domain}";
        SEARXNG_SAFE_SEARCH = "0";
        TMPDIR = "/tmp";
      };
      pidsLimit = 2048;
      memory = "8g";
      cpus = 4;
      tmpfs = [ ];
      volumes = [
        {
          hostPath = "${baseDir}/home";
          containerPath = home;
          customPermissionScript = # sh
            ''
              mkdir -p "${baseDir}/home/.ssh" "${baseDir}/home/.config/attic"
              chown 5021:5000 "${baseDir}/home" "${baseDir}/home/.ssh" "${baseDir}/home/.config" "${baseDir}/home/.config/attic"
              chmod 0700 "${baseDir}/home" "${baseDir}/home/.ssh"
              ${pkgs.acl}/bin/setfacl -m g:admin:rwx,d:g:admin:rwx "${baseDir}/home"
            '';
        }
        {
          hostPath = "${baseDir}/cache";
          isCache = true;
          containerPath = "${home}/.cache";
        }
        {
          hostPath = "/mnt/SSD/apps/workspaces";
          sharedDataset = "workspaces";
          containerPath = "/workspace";
        }
        {
          hostPath = "/mnt/SSD/agent-config";
          sharedDataset = "agent-config";
          containerPath = "/agent-config";
          customPermissionScript = ":";
        }
        {
          hostPath = "${baseDir}/tmp";
          isCache = true;
          containerPath = "/tmp";
          customPermissionScript = # sh
            ''
              ${lib.getExe' pkgs.findutils "find"} "${baseDir}/tmp" -xdev -mindepth 1 -delete
              chown 5021:5000 "${baseDir}/tmp"
              chmod 0700 "${baseDir}/tmp"
            '';
        }
        {
          hostPath = "/run/agent-exec";
          containerPath = "/run/agent-exec";
          readOnly = true;
          customPermissionScript = ":";
        }
        {
          hostPath = "/run/agent-vm";
          containerPath = "/run/agent-vm";
          readOnly = true;
          customPermissionScript = ":";
        }
        {
          hostPath = "${sshConfig}";
          containerPath = "${home}/.ssh/config";
          readOnly = true;
        }
        {
          hostPath = config.sops.secrets.openchamber-ssh-key.path;
          containerPath = "${home}/.ssh/id_ed25519";
          readOnly = true;
        }
      ]
      ++ lib.optional atticEnabled {
        hostPath = config.sops.templates."t3code-attic-config".path;
        containerPath = "${home}/.config/attic/config.toml";
        readOnly = true;
      };
    };
    web = {
      port = 3000;
      access = "admin-only";
      probe.path = "/.well-known/t3/environment";
      # Re-declare the security headers without X-Frame-Options: nginx drops
      # server-level add_header directives when a location defines its own.
      # T3 Code sends X-Frame-Options: DENY + frame-ancestors 'none' on its app
      # and auth pages, while leaving sandboxed /api/assets/* previews frameable
      # by linked T3 Code desktop/mobile clients on other origins.
      nginx.extraConfig = # nginx
        ''
          client_max_body_size 256M;
          add_header X-Content-Type-Options nosniff;
          add_header Referrer-Policy strict-origin-when-cross-origin;
          add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        '';
    };
  };
}
