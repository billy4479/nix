{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  name = "postgresql";
  id = 130;
  # Kept local (instead of reading config.nerdctl-containers) so this file
  # stays evaluable on hosts without the containers module.
  # Must match containers/module.nix: uid = 5000 + id, gid = 5000.
  uid = 5000 + id;
  dataDir = "/mnt/SSD/apps/postgresql/18";
  backupDir = "/mnt/HDD/apps/postgresql/backups";
  containerDataDir = "/var/lib/postgresql/data";

  postgresqlVersion = "18.7";
  pgvectorVersion = "0.8.7";
  vectorchordVersion = "1.1.1";
  expectedExtensions = "cube:1.5,earthdistance:1.2,pg_trgm:1.6,unaccent:1.1,uuid-ossp:1.1,vchord:${vectorchordVersion},vector:${pgvectorVersion}";

  postgresql = pkgs.postgresql_18.withPackages (extensions: [
    extensions.pgvector
    extensions.vectorchord
  ]);

  localeArchive = "${pkgs.glibcLocales}/lib/locale/locale-archive";

  entrypoint = pkgs.writeShellApplication {
    name = "postgresql-entrypoint";
    runtimeInputs = [
      pkgs.coreutils
      postgresql
    ];
    text = # sh
      ''
        pgdata="''${PGDATA:-${containerDataDir}}"

        if [ ! -f "$pgdata/PG_VERSION" ]; then
          echo "Refusing to start PostgreSQL: $pgdata/PG_VERSION does not exist." >&2
          echo "Initialize the cluster explicitly with postgresql-init.service." >&2
          exit 1
        fi

        data_version=$(tr -d '[:space:]' <"$pgdata/PG_VERSION")
        if [ "$data_version" != "18" ]; then
          echo "Refusing to start PostgreSQL 18 with data directory version $data_version." >&2
          exit 1
        fi

        exec postgres -D "$pgdata" -c config_file=/etc/postgresql/postgresql.conf
      '';
  };

  init = pkgs.writeShellApplication {
    name = "postgresql-init";
    runtimeInputs = [
      pkgs.coreutils
      postgresql
    ];
    text = # sh
      ''
        if [ -e "${dataDir}/PG_VERSION" ]; then
          echo "Refusing to initialize PostgreSQL: ${dataDir}/PG_VERSION already exists." >&2
          exit 1
        fi

        if [ -n "$(ls -A "${dataDir}")" ]; then
          echo "Refusing to initialize PostgreSQL: ${dataDir} is not empty." >&2
          exit 1
        fi

        exec initdb \
          --pgdata="${dataDir}" \
          --username=postgres \
          --encoding=UTF8 \
          --locale=en_US.UTF-8 \
          --data-checksums \
          --auth-local=peer \
          --auth-host=scram-sha-256
      '';
  };

  test = pkgs.callPackage ./test.nix {
    inherit
      expectedExtensions
      localeArchive
      postgresql
      ;
  };
in
{
  # The database relies on optimistic overcommit for its memory accounting.
  boot.kernel.sysctl."vm.overcommit_memory" = lib.mkIf (options ? nerdctl-containers) 1;

  polpetta.services.${name} = {
    container = {
      inherit id;
      memory = "4g";

      userName = "postgres";
      # Keep the client tools available by name for maintenance via nerdctl exec.
      copyToRoot = [
        pkgs.glibcLocales
        postgresql
      ];
      entrypoint = [ (lib.getExe entrypoint) ];

      environment = {
        PGDATA = containerDataDir;
        # libpq clients exec'd into the container (psql, pg_dump, pg_restore,
        # vacuumdb) pick this up and find the socket without -h.
        PGHOST = "/tmp";
        HOME = "/tmp";
        LANG = "en_US.UTF-8";
        LC_ALL = "en_US.UTF-8";
        LOCALE_ARCHIVE = localeArchive;
        PATH = "/bin";
      };

      volumes = [
        {
          hostPath = dataDir;
          containerPath = containerDataDir;
        }
        {
          hostPath = "${./postgresql.conf}";
          containerPath = "/etc/postgresql/postgresql.conf";
          readOnly = true;
        }
        {
          hostPath = "${./pg_hba.conf}";
          containerPath = "/etc/postgresql/pg_hba.conf";
          readOnly = true;
        }
      ];

      readOnlyRootfs = true;
      extraOptions = [
        "--shm-size=128m"
      ];
      stopTimeout = 120;
    };

    # The listen port is implicit in the postgres image; declare it so it can
    # be probed. local raw ports are never tunneled.
    raw = [
      {
        port = 5432;
        access = "local";
        allowedSources = [
          "10.0.1.3/32"
          "10.0.1.24/32"
        ];
        probe.enable = true;
      }
    ];
  };

  assertions = lib.mkIf (options ? nerdctl-containers) [
    {
      assertion = pkgs.postgresql_18.version == postgresqlVersion;
      message = "PostgreSQL changed from ${postgresqlVersion} to ${pkgs.postgresql_18.version}. Review the release notes and docs/deployments/postgresql-migration.md before updating the version guard.";
    }
    {
      assertion = pkgs.postgresql18Packages.pgvector.version == pgvectorVersion;
      message = "Review Immich compatibility before changing pgvector ${pgvectorVersion}.";
    }
    {
      assertion = pkgs.postgresql18Packages.vectorchord.version == vectorchordVersion;
      message = "Review Immich compatibility before changing VectorChord ${vectorchordVersion}.";
    }
  ];

  systemd.services.postgresql-init = lib.mkIf (options ? nerdctl-containers) {
    description = "Explicitly initialize the PostgreSQL 18 data directory";
    path = [ postgresql ];
    environment = {
      LANG = "en_US.UTF-8";
      LC_ALL = "en_US.UTF-8";
      LOCALE_ARCHIVE = localeArchive;
    };
    serviceConfig = {
      Type = "oneshot";
      User = "container-${toString uid}";
      Group = "containers";
      UMask = "0077";
      ExecStart = lib.getExe init;
    };
    unitConfig.RequiresMountsFor = dataDir;
  };

  systemd.services.postgresql-backup = lib.mkIf (options ? nerdctl-containers) {
    description = "Dump all PostgreSQL databases to HDD backup storage";
    after = [
      "nerdctl-${name}.service"
      "zfs-mount.service"
    ];
    requires = [ "nerdctl-${name}.service" ];
    path = with pkgs; [
      coreutils
      findutils
      gzip
      nerdctl
    ];
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      UMask = "0077";
      TimeoutStartSec = "30min";
    };
    unitConfig.RequiresMountsFor = [ "/mnt/HDD/apps" ];
    script = # sh
      ''
        set -euo pipefail

        install -d -m 0700 ${lib.escapeShellArg backupDir}
        tmp=$(mktemp "${backupDir}/.pg_dumpall.XXXXXX")
        trap 'rm -f "$tmp"' EXIT

        nerdctl \
          --address /run/containerd/containerd.sock \
          --namespace default \
          exec ${name} /bin/pg_dumpall \
          --host=/tmp \
          --username=postgres \
          --clean \
          --if-exists | gzip -9 >"$tmp"

        test -s "$tmp"
        target="${backupDir}/pg_dumpall-$(date -u +%Y%m%dT%H%M%SZ).sql.gz"
        mv "$tmp" "$target"
        ln -sfn "$(basename "$target")" "${backupDir}/latest.sql.gz"
        find ${lib.escapeShellArg backupDir} -maxdepth 1 -name 'pg_dumpall-*.sql.gz' -mtime +7 -delete

        install -d -m 0755 /var/lib/prometheus-node-exporter
        printf 'postgresql_backup_last_success_seconds %s\n' "$(date +%s)" \
          >/var/lib/prometheus-node-exporter/.postgresql_backup.prom.tmp
        chmod 0644 /var/lib/prometheus-node-exporter/.postgresql_backup.prom.tmp
        mv /var/lib/prometheus-node-exporter/.postgresql_backup.prom.tmp \
          /var/lib/prometheus-node-exporter/postgresql_backup.prom
      '';
  };

  systemd.timers.postgresql-backup = lib.mkIf (options ? nerdctl-containers) {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:30:00";
      RandomizedDelaySec = "30m";
      Persistent = true;
    };
  };

  systemd.services."nerdctl-${name}" = lib.mkIf (options ? nerdctl-containers) {
    postStart = # sh
      ''
        missing_container_attempts=0
        until ${lib.getExe pkgs.nerdctl} \
          --address /run/containerd/containerd.sock \
          --namespace default \
          exec ${name} /bin/pg_isready \
          --host=/tmp \
          --username=postgres \
          --dbname=postgres; do
          if ${lib.getExe pkgs.nerdctl} \
            --address /run/containerd/containerd.sock \
            --namespace default \
            inspect ${name} >/dev/null 2>&1; then
            missing_container_attempts=0
          else
            missing_container_attempts=$((missing_container_attempts + 1))
            if [ "$missing_container_attempts" -ge 10 ]; then
              echo "PostgreSQL container exited before becoming ready" >&2
              exit 1
            fi
          fi

          ${lib.getExe' pkgs.coreutils "sleep"} 1
        done
      '';
    serviceConfig.TimeoutStartSec = "infinity";
    unitConfig.RequiresMountsFor = dataDir;
  };

  systemd.tmpfiles.rules = lib.mkIf (options ? nerdctl-containers) [
    "d ${dataDir} 0700 container-${toString uid} containers - -"
  ];

  environment.systemPackages = lib.mkIf (options ? nerdctl-containers) [ pkgs.rsync ];

  system.build = lib.mkIf (options ? nerdctl-containers) {
    postgresqlImage = config.system.build.containerImages.${name};
    postgresqlPackage = postgresql;
    postgresqlTest = test;
  };
}
