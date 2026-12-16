{
  config,
  domain,
  lib,
  options,
  pkgs,
  ...
}:
let
  name = "wa-backup";
  port = 4480;
  baseDir = "/mnt/SSD/apps/${name}";
  syncthingWhatsAppDir = "/mnt/HDD/apps/syncthing/WHATSAPP NEWNEW/WhatsApp";

  entrypoint =
    pkgs.writeShellScript "wa-backup-entrypoint" # sh
      ''
        set -eu

        STAMP_FILE="/data/.crypt15-stamp"
        CRYPT_DB="''${WA_CRYPT_DB_PATH:-/whatsapp/Databases/msgstore.db.crypt15}"
        OUT_DB="''${WA_DB_PATH:-/data/msgstore.db}"
        INTERVAL="''${WA_SYNC_INTERVAL_SECS:-600}"

        sync_db() {
          if [ ! -f "$CRYPT_DB" ]; then
            echo "wa-backup: encrypted backup not found at $CRYPT_DB" >&2
            return 1
          fi

          current_stamp="$(${pkgs.coreutils}/bin/stat -c '%Y:%s' "$CRYPT_DB")"
          prev_stamp=""
          if [ -f "$STAMP_FILE" ]; then
            prev_stamp="$(${pkgs.coreutils}/bin/cat "$STAMP_FILE")"
          fi

          if [ -f "$OUT_DB" ] && [ -f "''${SEARCH_DB_PATH:-/data/search.db}" ] && [ "$current_stamp" = "$prev_stamp" ]; then
            return 0
          fi

          if [ -z "''${WA_CRYPT_KEY:-}" ]; then
            echo "wa-backup: WA_CRYPT_KEY is not set" >&2
            return 1
          fi

          clean_key="$(printf '%s' "$WA_CRYPT_KEY" | ${pkgs.coreutils}/bin/tr -d '[:space:]')"
          tmp_db="''${OUT_DB}.tmp"
          ${pkgs.coreutils}/bin/rm -f "$tmp_db"

          echo "wa-backup: decrypting $CRYPT_DB..."
          ${lib.getExe pkgs.wa-crypt-tools} -y "$clean_key" "$CRYPT_DB" "$tmp_db"
          ${pkgs.coreutils}/bin/mv -f "$tmp_db" "$OUT_DB"

          echo "wa-backup: building FTS5 search index..."
          ${pkgs.wa-backup}/bin/wa-backup-index

          printf '%s' "$current_stamp" > "$STAMP_FILE"
          echo "wa-backup: live database sync complete."
        }

        sync_db || echo "wa-backup: initial sync failed; starting server anyway" >&2

        (
          while ${pkgs.coreutils}/bin/sleep "$INTERVAL"; do
            sync_db || echo "wa-backup: periodic sync failed" >&2
          done
        ) &
        sync_pid="$!"

        ${lib.getExe pkgs.wa-backup} &
        app_pid="$!"

        cleanup() {
          kill "$sync_pid" "$app_pid" 2>/dev/null || true
          wait "$sync_pid" "$app_pid" 2>/dev/null || true
        }
        trap cleanup EXIT
        trap 'exit 0' TERM INT

        wait "$app_pid"
      '';
in
{
  # sops key (in secrets-repo, serverone.yaml):
  #   wa-backup:
  #     crypt15-key: "<64-character hex key>"
  sops.secrets = lib.mkIf ((options.polpetta or { }) ? containers) {
    wa-backup-crypt15-key.key = "wa-backup/crypt15-key";
  };

  sops.templates."wa-backup-env" = lib.mkIf ((options.polpetta or { }) ? containers) {
    content = # sh
      ''
        WA_CRYPT_KEY=${config.sops.placeholder."wa-backup-crypt15-key"}
      '';
    restartUnits = [ "${name}.service" ];
  };

  polpetta.services.${name} = {
    container = {
      id = 34;
      memory = "2g";
      startTimeout = 180;
      entrypoint = [ entrypoint ];

      environment = {
        PORT = toString port;
        ORIGIN = "https://${name}.${domain}";
        BODY_SIZE_LIMIT = "128M";
        WA_CRYPT_DB_PATH = "/whatsapp/Databases/msgstore.db.crypt15";
        WA_DB_PATH = "/data/msgstore.db";
        SEARCH_DB_PATH = "/data/search.db";
        CONTACTS_DB_PATH = "/data/contacts.db";
        CONTACTS_CSV_PATH = "/data/contacts.csv";
        WA_MEDIA_ROOT = "/whatsapp";
        WA_SYNC_INTERVAL_SECS = "600";
      };

      environmentFiles = [ config.sops.templates."wa-backup-env".path ];

      volumes = [
        {
          hostPath = baseDir;
          containerPath = "/data";
        }
        {
          hostPath = syncthingWhatsAppDir;
          sharedDataset = "syncthing";
          containerPath = "/whatsapp";
          readOnly = true;
        }
      ];
    };

    web = {
      inherit port;
      access = "admin-only";
      probe.path = "/api/health";
      nginx.extraConfig = # nginx
        ''
          client_max_body_size 128M;
        '';
    };
  };
}
