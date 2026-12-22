{
  config,
  options,
  pkgs,
  lib,
  ...
}:
let
  name = "jellyfin";
  containerId = 10;
  # Matches nerdctl-containers' uid for this container (5000 + id by
  # default); the seeded plugin files must be owned by it so Jellyfin can
  # write its meta.json next to the dlls.
  containerUid = config.polpetta.services.jellyfin.container.uid;
  baseHDDDir = "/mnt/HDD/torrent";
  baseSSDDir = "/mnt/SSD/apps/${name}";

  # SSO-Auth plugin (https://github.com/9p4/jellyfin-plugin-sso), pinned to a
  # release zip and unpacked into the layout Jellyfin scans recursively under
  # <datadir>/plugins: plugins/SSO-Auth/<version>/*.dll. Jellyfin 12 auto-loads
  # such a manifest-free folder (no meta.json needed); the Duende dlls are the
  # plugin's bundled OIDC client libraries and must sit beside SSO-Auth.dll.
  # The zip's meta.json is dropped on purpose: the server only reads it at the
  # plugin-folder root, and a root manifest would pin targetAbi 10.11 (harmless
  # but pointless for a read-only folder the catalog never manages).
  ssoAuthPlugin = pkgs.stdenvNoCC.mkDerivation rec {
    pname = "jellyfin-plugin-sso-auth";
    version = "4.0.0.4";

    src = pkgs.fetchurl {
      url = "https://github.com/9p4/jellyfin-plugin-sso/releases/download/v${version}/sso-authentication_${version}.zip";
      hash = "sha256-wJ8WujEFmkNN3X+BHk+WCNS0xFFMyApb8cozvuYeEQc=";
    };

    nativeBuildInputs = [ pkgs.unzip ];

    # The release zip contains the dlls (and meta.json) at its root, without a
    # wrapping directory.
    sourceRoot = ".";

    installPhase = # sh
      ''
        mkdir -p $out/plugins/SSO-Auth/${version}
        install -m 0644 \
          SSO-Auth.dll Duende.IdentityModel.dll Duende.IdentityModel.OidcClient.dll \
          $out/plugins/SSO-Auth/${version}
      '';
  };
  # Moonbase plugin (https://github.com/Moonfin-Client/Plugin), companion server
  # plugin for Moonfin clients. The release zip also bundles ~188MB of static
  # Moonfin Web assets under frontend/; those stay in the Nix store and are
  # served read-only via MOONFIN_WEB_ROOT instead of being copied into the
  # snapshotted config volume on every start.
  moonbasePlugin = pkgs.stdenvNoCC.mkDerivation rec {
    pname = "jellyfin-plugin-moonbase";
    tag = "3.2.0";
    version = "${tag}.0";

    src = pkgs.fetchurl {
      url = "https://github.com/Moonfin-Client/Plugin/releases/download/${tag}/Moonfin.Server-${version}.zip";
      hash = "sha256-FIOAHjILG8vpFCDpLLLpA1kYVjKaHD34pfFpxVT8cS0=";
    };

    nativeBuildInputs = [ pkgs.unzip ];

    sourceRoot = ".";

    installPhase = # sh
      ''
        mkdir -p $out/plugins/Moonbase/${version}
        install -m 0644 \
          Moonfin.Server.dll SharpCompress.dll \
          $out/plugins/Moonbase/${version}
        cp -r frontend $out/frontend
      '';
  };
in
{
  # Seed the plugins into the rw config volume before the container starts.
  # The unit's preStart runs as root on every start, so a deploy applies the
  # plugins immediately without needing a reboot. tmpfiles cannot do this job
  # here: rules only apply at boot (switches never run them), and systemd's
  # chase() refuses to canonicalize this volume at all, because
  # /mnt/SSD/apps/jellyfin is owned by uid 5000 and config/ by the container's
  # 5010 (an "unsafe path transition" under CHASE_SAFE), so any rule below
  # /config aborts before copying. The dlls are chowned to the container user
  # because Jellyfin 12 writes meta.json next to them on every start: the same
  # write that made the previous read-only store bind crash with EROFS.
  # Reseeding on every start is cheap and self-healing; version bumps land in a
  # fresh directory while the old one stays for reference.
  systemd.services = lib.mkIf ((options.polpetta or { }) ? containers) {
    jellyfin.preStart =
      lib.mkAfter # sh
        ''
          sso_dir=${baseSSDDir}/config/plugins/SSO-Auth/${ssoAuthPlugin.version}
          mkdir -p "$sso_dir"
          install -m 0644 \
            ${ssoAuthPlugin}/plugins/SSO-Auth/${ssoAuthPlugin.version}/*.dll \
            "$sso_dir/"
          chown -R ${toString containerUid}:5000 ${baseSSDDir}/config/plugins/SSO-Auth

          moonbase_dir=${baseSSDDir}/config/plugins/Moonbase/${moonbasePlugin.version}
          mkdir -p "$moonbase_dir"
          install -m 0644 \
            ${moonbasePlugin}/plugins/Moonbase/${moonbasePlugin.version}/*.dll \
            "$moonbase_dir/"
          chown -R ${toString containerUid}:5000 ${baseSSDDir}/config/plugins/Moonbase
        '';
  };

  polpetta.services.jellyfin = {
    container = {
      copyToRoot = with pkgs; [
        intel-media-driver
        intel-vaapi-driver
        vpl-gpu-rt
      ];
      entrypoint = [ (lib.getExe pkgs.jellyfin) ];
      cmd = [
        "--datadir=/config"
        "--cachedir=/cache"
      ];

      id = containerId;
      egress.internet = true;
      # Jellyfin + ffmpeg peak around ~500MB; the rest covers the RAM-backed
      # /transcode tmpfs (tmpfs pages count toward the container memory limit).
      memory = "6g";

      tmpfs = [
        "/tmp:size=1g"
        "/transcode:size=4g"
      ];

      volumes = [
        {
          hostPath = baseHDDDir;
          sharedDataset = "torrent";
          containerPath = "/media";
          readOnly = true;
        }
        {
          hostPath = "/mnt/HDD/generic";
          sharedDataset = "hdd-generic";
          containerPath = "/generic-media";
          readOnly = true;
        }
        {
          hostPath = "${baseSSDDir}/config";
          containerPath = "/config";
        }
        {
          hostPath = "${baseSSDDir}/metadata";
          isCache = true;
          containerPath = "/config/metadata";
        }
        {
          hostPath = "${baseSSDDir}/log";
          isCache = true;
          containerPath = "/config/log";
        }
        {
          hostPath = "${baseSSDDir}/cache";
          isCache = true;
          containerPath = "/cache";
        }
      ];

      environment = {
        HOME = "/cache";
        XDG_CACHE_HOME = "/cache";
        LIBVA_DRIVER_NAME = "iHD";
        LIBVA_DRIVERS_PATH = "${pkgs.intel-media-driver}/lib/dri:${pkgs.intel-vaapi-driver}/lib/dri";
        MOONFIN_WEB_ROOT = "${moonbasePlugin}/frontend";
      };

      devices = [ "/dev/dri" ];
    };

    web = {
      port = 8096;
      access = "tailnet";
      integrationClients = [
        "bazarr"
        "seerr"
      ];
      probe.path = "/health";
      nginx.extraConfig = ''
        proxy_buffering off;
        proxy_read_timeout 3600;
        send_timeout 3600;
      '';
    };
  };
}
