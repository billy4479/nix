{ lib }:
lib.types.submodule (
  { config, ... }:
  {
    options = {
      id = lib.mkOption {
        type = lib.types.ints.between 2 255;
        description = "Container ID (2 to 255), used for its IP address (10.0.1.<id>).";
      };

      uid = lib.mkOption {
        type = lib.types.int;
        default = 5000 + config.id;
        defaultText = lib.literalExpression "5000 + config.id";
        description = "UID used to run the container and own its writable volumes.";
      };

      userName = lib.mkOption {
        type = lib.types.strMatching "[a-z_][a-z0-9_-]*";
        default = config.environment.USER or "container-${toString config.uid}";
        defaultText = lib.literalExpression ''environment.USER or "container-''${toString uid}"'';
        description = ''
          Name of the configured UID in the container's passwd file. Its home and
          shell follow environment.HOME and environment.SHELL, defaulting to
          /var/empty and /bin/sh. This does not change the runtime UID or GID.
        '';
      };

      copyToRoot = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [ ];
        description = ''
          Additional packages and filesystem trees to expose in the container root.
          A shell, CA certificates, coreutils, and identity/NSS/hosts files are
          included automatically.
        '';
      };

      useNginx = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Whether this container is served through the nginx reverse proxy.";
      };

      capabilities = lib.mkOption {
        type = lib.types.listOf (lib.types.strMatching "CAP_[A-Z0-9_]+");
        default = [ ];
        description = "Linux capabilities to retain after dropping the default capability set.";
      };

      memory = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[1-9][0-9]*[bkmgBKMG]?");
        default = null;
        description = ''
          Hard memory limit for the container, mapped to systemd MemoryMax
          (e.g. "8g"). Processes exceeding it are OOM killed. tmpfs mounts
          count towards this limit.
        '';
      };

      cpus = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.addCheck (lib.types.either lib.types.int lib.types.float) (v: v > 0)
        );
        default = null;
        description = ''
          Number of CPUs the container may use, mapped to systemd CPUQuota
          (e.g. 4 -> 400%, 1.5 -> 150%).
        '';
      };

      pidsLimit = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "Maximum number of tasks/PIDs allowed in the container (systemd TasksMax).";
      };

      nofileLimit = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "Open file descriptor limit for the container (systemd LimitNOFILE).";
      };

      shmSize = lib.mkOption {
        type = lib.types.strMatching "[1-9][0-9]*[bkmgBKMG]?";
        default = "64m";
        description = "Size of the private /dev/shm tmpfs mount inside the container.";
      };

      devices = lib.mkOption {
        type = lib.types.listOf (lib.types.strMatching "/dev/.+");
        default = [ ];
        description = "Host device paths (e.g. /dev/dri) to expose inside the container.";
      };

      netSysctls = lib.mkOption {
        type = lib.types.attrsOf (lib.types.either lib.types.str lib.types.int);
        default = { };
        description = "Network sysctls applied inside the container's network namespace before startup.";
      };

      hostNixDaemon = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Expose the host /nix/store read-only and the host nix-daemon socket
          inside the container (with NIX_REMOTE=daemon) instead of mounting only
          this container's closure. Intended for trusted admin dev environments
          such as t3code.
        '';
      };

      volumes = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              hostPath = lib.mkOption { type = lib.types.str; };
              containerPath = lib.mkOption { type = lib.types.str; };
              readOnly = lib.mkOption {
                type = lib.types.bool;
                default = false;
              };
              isCache = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Whether the entire volume is rebuildable and can be excluded from snapshots and backups.";
              };
              sharedDataset = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Name of a host-managed ZFS dataset shared by one or more volumes.";
              };
              customPermissionScript = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Custom shell script to set permissions. Replaces the default recursive chown behavior.";
              };
            };
          }
        );
        default = [ ];
        description = "List of volumes to bind-mount.";
      };

      dns = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "10.0.1.11";
        description = "DNS server written to /etc/resolv.conf inside the container.";
      };

      mtu = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "Optional MTU for the container's eth0 interface (e.g. 1280 for Tailscale-only QUIC services).";
      };

      egress = {
        internet = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Allow initiating outbound connections to the public internet.";
        };

        tailnet = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Allow initiating outbound connections to tailnet peers over tailscale0.";
        };
      };

      tmpfs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "/tmp:size=128m" ];
        description = ''
          List of tmpfs mounts (path or path:options). tmpfs lives in RAM and
          counts towards the container's memory usage, so /tmp is capped by
          default.
        '';
      };

      runByUser = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to run the container with its configured UID and the containers GID.";
      };

      noNewPrivileges = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to prevent the container processes from gaining privileges through exec.";
      };

      environment = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "Environment variables.";
      };

      environmentFiles = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Files containing environment variables (systemd EnvironmentFile).";
      };

      ports = lib.mkOption {
        type = lib.types.listOf (lib.types.strMatching "[0-9]+:[0-9]+/(tcp|udp)");
        default = [ ];
        description = "Host port publications in '<hostPort>:<containerPort>/<proto>' format.";
      };

      cmd = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Runtime arguments appended to the entrypoint.";
      };

      workingDirectory = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Working directory for the container process.";
      };

      entrypoint = lib.mkOption {
        type = lib.types.nonEmptyListOf (lib.types.coercedTo lib.types.package toString lib.types.str);
        description = "Application executable and fixed arguments.";
      };

      dependsOn = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Names of other containers that should be started before this one.";
      };

      stopTimeout = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "Seconds before systemd sends SIGKILL when stopping the container.";
      };

      startTimeout = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "Seconds before the unit's start job times out; null keeps systemd's 90s default.";
      };

      extraPreStart = lib.mkOption {
        type = lib.types.lines;
        default = "";
        description = ''
          Extra shell lines appended to the unit's preStart before the container
          starts (runs as root on the host).
        '';
      };
    };
  }
)
