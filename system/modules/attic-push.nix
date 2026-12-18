{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.polpetta.atticPush;
  queueDir = "/var/lib/attic-push/queue";

  enqueueHook = pkgs.writeShellApplication {
    name = "attic-post-build-enqueue";
    runtimeInputs = [ pkgs.coreutils ];
    text = # sh
      ''
        set -eu
        [ -n "''${OUT_PATHS:-}" ] || exit 0
        mkdir -p ${lib.escapeShellArg queueDir}
        tmp="$(mktemp ${lib.escapeShellArg "${queueDir}/.enqueue.XXXXXX"})"
        # shellcheck disable=SC2086
        printf '%s\n' $OUT_PATHS >"$tmp"
        mv "$tmp" "${queueDir}/$(date +%s%N)-$$.paths"
      '';
  };

  pushWorker = pkgs.writeShellApplication {
    name = "attic-push-worker";
    runtimeInputs = [
      pkgs.attic-client
      pkgs.coreutils
      pkgs.curl
      pkgs.findutils
    ];
    text = # sh
      ''
        set -euo pipefail

        queue_dir=${lib.escapeShellArg queueDir}
        [ -d "$queue_dir" ] || exit 0

        # Drop stale queue files older than 2 days so offline machines and
        # persistently failing paths do not loop indefinitely.
        find "$queue_dir" -maxdepth 1 -type f -name '*.paths' -mtime +2 -delete

        if [ -z "$(find "$queue_dir" -maxdepth 1 -type f -name '*.paths' -print -quit)" ]; then
          exit 0
        fi

        token_file=${lib.escapeShellArg config.sops.secrets.attic-push-token.path}
        if [ ! -s "$token_file" ]; then
          echo "Attic push token missing or empty at $token_file; skipping upload." >&2
          exit 0
        fi

        # Fast reachability probe (Attic returns 404 on /; any HTTP status means
        # the server is reachable over LAN/tailnet).
        if ! curl -sS --max-time 3 -o /dev/null ${lib.escapeShellArg "${cfg.endpoint}/"}; then
          echo "Attic server ${cfg.endpoint} is unreachable; keeping queued batches for retry." >&2
          exit 0
        fi

        export XDG_CONFIG_HOME="''${RUNTIME_DIRECTORY:-/run/attic-push}"
        install -d -m 0700 "$XDG_CONFIG_HOME/attic"
        token="$(tr -d '\r\n' <"$token_file")"
        (
          umask 077
          cat >"$XDG_CONFIG_HOME/attic/config.toml" <<EOF
        default-server = "polpetta"

        [servers.polpetta]
        endpoint = "${cfg.endpoint}"
        token = "$token"
        EOF
        )

        # Push in batches of queue files so a single failing path does not
        # keep hundreds of already-uploaded queue files stuck for retry.
        batch_size=50
        failed_batches=0
        while true; do
          # Coalesce rapid bursts of small builds into a single push batch.
          sleep 2

          mapfile -t files < <(find "$queue_dir" -maxdepth 1 -type f -name '*.paths' | sort)
          [ "''${#files[@]}" -gt 0 ] || break

          for ((i = 0; i < ''${#files[@]}; i += batch_size)); do
            batch=("''${files[@]:i:batch_size}")
            existing=()
            while IFS= read -r path; do
              [ -n "$path" ] && [ -e "$path" ] && existing+=("$path")
            done < <(sort -u "''${batch[@]}")

            if [ "''${#existing[@]}" -gt 0 ]; then
              if ! printf '%s\n' "''${existing[@]}" | attic push --no-closure --jobs 2 --stdin "polpetta:${cfg.cache}"; then
                failed_batches=$((failed_batches + 1))
                continue
              fi
            fi

            rm -f -- "''${batch[@]}"
          done

          # Leave failing batches for the periodic timer instead of tight-looping.
          [ "$failed_batches" -eq 0 ] || break

          if [ -z "$(find "$queue_dir" -maxdepth 1 -type f -name '*.paths' -print -quit)" ]; then
            break
          fi
        done

        if [ "$failed_batches" -gt 0 ]; then
          echo "attic push failed for $failed_batches batch(es); keeping failed batch(es) for retry." >&2
        fi
      '';
  };
in
{
  options.polpetta.atticPush = {
    enable = lib.mkEnableOption "non-blocking post-build-hook pushing to Attic";

    endpoint = lib.mkOption {
      type = lib.types.str;
      default = "https://attic.polpetta.online";
      description = "Attic server endpoint URL.";
    };

    cache = lib.mkOption {
      type = lib.types.str;
      default = "main";
      description = "Attic cache name to push to.";
    };
  };

  config = lib.mkIf cfg.enable {
    sops.secrets.attic-push-token.key = "attic/push-token";

    nix.settings.post-build-hook = lib.getExe enqueueHook;

    systemd.tmpfiles.rules = [
      "d ${queueDir} 0755 root root -"
    ];

    systemd.services.attic-push = {
      description = "Upload locally built Nix store paths to Attic";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig = {
        # Path-triggered builds can finish in rapid bursts; never trip
        # start-limit-hit and fail attic-push.path.
        StartLimitIntervalSec = 0;
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe pushWorker;
        RuntimeDirectory = "attic-push";
        RuntimeDirectoryMode = "0700";
        Nice = 10;
        IOSchedulingClass = "idle";
      };
    };

    systemd.paths.attic-push = {
      description = "Trigger Attic upload when Nix builds enqueue store paths";
      wantedBy = [ "multi-user.target" ];
      pathConfig = {
        PathChanged = queueDir;
        Unit = "attic-push.service";
      };
    };

    systemd.timers.attic-push = {
      description = "Retry queued Attic uploads periodically (e.g. after coming back online)";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitInactiveSec = "15min";
      };
    };
  };
}
