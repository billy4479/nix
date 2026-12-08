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
        test -f /agent-config/AGENTS.md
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
        trap 'exit 143' TERM
        trap 'exit 130' INT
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
        nix
        nh
        git
        t3code
      ])
      ++ import ../agent-runtime/t3-tools.nix { inherit pkgs; }
      ++ [
        (lib.hiPrio skills.opencode)
        direnv
        (lib.hiPrio agentUp)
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
    Host computerone portatilo serverone vps-proxy
      User billy
      IdentityFile ${home}/.ssh/id_ed25519
      IdentitiesOnly yes
      StrictHostKeyChecking accept-new
  '';
  # The container builds for every host, computerone included: keep the CUDA
  # cache even though serverone itself has no GPU.
  caches = import ../../flake/caches.nix { cudaSupport = true; };
  files = pkgs.symlinkJoin {
    name = "t3code-container-config";
    paths = [
      (pkgs.writeTextDir "/etc/nix/nix.conf" ''
        experimental-features = nix-command flakes
        sandbox = false
        build-users-group =
        warn-dirty = false

        substituters = ${lib.concatStringsSep " " caches.substituters}
        trusted-public-keys = ${lib.concatStringsSep " " caches.trusted-public-keys}
      '')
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
  sops.secrets = lib.mkIf (options ? nerdctl-containers) {
    # Keep the existing agent identity without changing the encrypted secret.
    openchamber-ssh-key = {
      owner = "container-${toString uid}";
      group = "containers";
      mode = "0400";
      restartUnits = [ "nerdctl-t3code.service" ];
    };
  };

  polpetta.services.t3code = {
    container = {
      inherit id uid;
      workingDirectory = "/workspace";
      copyToRoot = [
        runtime
        files
      ];
      entrypoint = [ entrypoint ];
      privateNixStore = {
        enable = true;
        hostPath = "${baseDir}/nix-root";
        seedPackages = [
          runtime
          files
          extensions
          entrypoint
        ];
      };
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
        XDG_CONFIG_HOME = "${home}/.config";
        XDG_DATA_HOME = "${home}/.local/share";
        XDG_STATE_HOME = "${home}/.local/state";
        PI_CODING_AGENT_DIR = "${home}/.pi/agent";
        T3CODE_PREVIEW_BROWSER_EXECUTABLE = "${lib.getExe development.chromium}";
        AGENTUP_URL = "https://agent-up.${domain}";
        SEARXNG_BASE_URL = "https://searxng.${domain}";
        SEARXNG_SAFE_SEARCH = "0";
        TMPDIR = "/tmp";
      };
      readOnlyRootfs = true;
      extraOptions = [
        "--pids-limit=2048"
      ];
      memory = "8g";
      cpus = 4;
      tmpfs = [ ];
      startTimeout = 1800;
      volumes = [
        {
          hostPath = "${baseDir}/home";
          containerPath = home;
          customPermissionScript = # sh
            ''
              mkdir -p "${baseDir}/home/.ssh"
              chown 5021:5000 "${baseDir}/home" "${baseDir}/home/.ssh"
              chmod 0700 "${baseDir}/home" "${baseDir}/home/.ssh"
              ${pkgs.acl}/bin/setfacl -m g:admin:rwx,d:g:admin:rwx "${baseDir}/home"
            '';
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
      ];
    };
    web = {
      port = 3000;
      access = "admin-only";
      probe.path = "/.well-known/t3/environment";
      nginx.extraConfig = ''
        client_max_body_size 256M;
      '';
    };
  };
  systemd.services.t3code-nix-gc = lib.mkIf (options ? nerdctl-containers) {
    description = "Prune stale T3 Code GC roots and collect build results";
    after = [ "nerdctl-t3code.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecCondition = "${pkgs.systemd}/bin/systemctl is-active --quiet nerdctl-t3code.service";
      ExecStart = "${lib.getExe pkgs.nerdctl} exec t3code /bin/nh clean user --elevation-strategy none --keep 5 --keep-since 7d --keep-one --max 107374182400";
      TimeoutStartSec = "30min";
    };
  };
  systemd.timers.t3code-nix-gc = lib.mkIf (options ? nerdctl-containers) {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "30min";
      Persistent = true;
    };
  };
}
