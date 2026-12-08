{
  pkgs,
  serverone,
  vps,
}:
let
  inherit (pkgs) lib;
  # Check every sops file consumed at container startup, not just this incident's
  # examples, so future secret-backed mounts cannot silently omit restarts.
  rendered = lib.attrValues serverone.sops.templates ++ lib.attrValues serverone.sops.secrets;
  consumerChecks = lib.concatLists (
    lib.mapAttrsToList (
      name: container:
      let
        paths = container.environmentFiles ++ map (volume: volume.hostPath) container.volumes;
      in
      map (secret: {
        unit = "nerdctl-${name}.service";
        restarts = secret.restartUnits;
      }) (lib.filter (secret: lib.elem secret.path paths) rendered)
    ) serverone.nerdctl-containers
  );
  volumePlan = serverone.polpetta.volumeDatasetPlan;
  failedAssertions = lib.filter (a: !a.assertion) serverone.assertions;
  guardedMounts = unit: serverone.systemd.services.${unit}.unitConfig.RequiresMountsFor;
  localExporters = map (name: serverone.services.prometheus.exporters.${name}) [
    "node"
    "smartctl"
    "zfs"
    "nginx"
    "blackbox"
  ];
in
assert lib.assertMsg (lib.all (
  consumer: lib.elem consumer.unit consumer.restarts
) consumerChecks) "Every container-consumed sops file must restart its consumer on rotation";
assert lib.assertMsg (lib.all
  (
    host:
    lib.all (
      interface:
      let
        unit = host.systemd.services."wireguard-${interface}".name;
      in
      lib.elem unit host.sops.secrets.wireguard-key.restartUnits
    ) (builtins.attrNames host.networking.wireguard.interfaces)
  )
  [
    serverone
    vps
  ]
) "Every wireguard interface must restart on key rotation";
assert serverone.systemd.timers.certbot-renew.timerConfig.OnCalendar == "*-*-* 00,12:00:00";
assert !(serverone.systemd.services.certbot-renew.serviceConfig.RemainAfterExit or false);
assert serverone.systemd.timers.postgresql-backup.timerConfig.OnCalendar == "*-*-* 03:30:00";
assert lib.elem "/mnt/HDD/apps" (guardedMounts "postgresql-backup");
assert vps.systemd.services.derper-derp-cert-sync.serviceConfig.TimeoutStartSec == "60s";
assert vps.systemd.timers.derper-derp-cert-sync.timerConfig.OnCalendar == "hourly";
assert lib.all (
  key: lib.hasPrefix "restrict,command=" key
) vps.users.users.derp-cert-sync.openssh.authorizedKeys.keys;
assert lib.all (
  container:
  !(container ? imageToPull)
  && !(container ? imageToBuild)
  && container.entrypoint != [ ]
  && lib.all lib.isDerivation container.copyToRoot
) (lib.attrValues serverone.nerdctl-containers);
assert lib.assertMsg (failedAssertions == [ ]) (
  lib.concatMapStringsSep "\n" (a: a.message) failedAssertions
);
assert volumePlan."/mnt/SSD/apps/t3code/nix-root".isCache;
assert lib.elem "/mnt/HDD/apps/immich/upload" (guardedMounts "nerdctl-immich-server");
assert lib.elem "/mnt/SSD/apps/postgresql/18" (guardedMounts "postgresql-init");
assert lib.elem "/mnt/SSD/apps/t3code/nix-root" (guardedMounts "nerdctl-t3code");
assert volumePlan."/mnt/SSD/apps/t3code/nix-root".dataset == "zroot/cache-t3code-nix-root";
assert volumePlan."/mnt/HDD/apps/immich/model-cache".dataset == "zroot/cache-immich-model-cache";
assert volumePlan."/mnt/SSD/apps/bind9/cache".isCache;
assert volumePlan."/mnt/SSD/apps/bind9/cache".dataset == "zroot/cache-bind9-cache";
assert volumePlan."/mnt/SSD/apps/workspaces".dataset == "ssd_pool/apps/workspaces";
assert lib.all (name: lib.elem "/mnt/SSD/apps/workspaces" (guardedMounts "nerdctl-${name}")) [
  "t3code"
  "syncthing"
];
assert lib.all
  (
    name:
    lib.any (
      v: v.hostPath == "/mnt/HDD/torrent" && v.sharedDataset == "torrent"
    ) serverone.nerdctl-containers.${name}.volumes
    && lib.elem "/mnt/HDD/torrent" (guardedMounts "nerdctl-${name}")
  )
  [
    "radarr"
    "sonarr"
    "qbittorrent"
    "jellyfin"
  ];
assert volumePlan."/mnt/HDD/torrent".dataset == "hdd_pool/torrent";
assert !(serverone.systemd.services ? agent-config-migration);
assert lib.all
  (
    interval:
    let
      unit = serverone.systemd.services."zfs-snapshot-${interval}";
    in
    lib.elem "zfs-mount.service" unit.after
    && lib.hasInfix "enforce ssd_pool/apps true" unit.preStart
    && lib.hasInfix "enforce zroot/cache-t3code-nix-root false" unit.preStart
    && lib.hasInfix "enforce hdd_pool/apps/immich-upload true" unit.preStart
    && lib.hasInfix "com.sun:auto-snapshot:${interval}" unit.preStart
  )
  [
    "frequent"
    "hourly"
    "daily"
    "weekly"
    "monthly"
  ];
assert !(serverone.nerdctl-containers ? openchamber);
assert !(serverone.systemd.services ? nerdctl-openchamber);
assert !(serverone.systemd.timers ? openchamber-nix-gc);
assert !(serverone.sops.secrets ? openchamber-env);
assert serverone.sops.secrets.openchamber-ssh-key.owner == "container-5021";
assert serverone.sops.secrets.openchamber-ssh-key.mode == "0400";
assert serverone.nerdctl-containers.t3code.uid == 5021;
assert serverone.nerdctl-containers.t3code.id != serverone.nerdctl-containers.outline.id;
assert serverone.nerdctl-containers.t3code.privateNixStore.wipeAboveGib == null;
assert serverone.nerdctl-containers.t3code.ports == [ ];
assert
  !(lib.any (
    volume: lib.hasPrefix "/home/t3/.agents/skills/" volume.containerPath
  ) serverone.nerdctl-containers.t3code.volumes);
assert serverone.systemd.timers.t3code-nix-gc.timerConfig.OnCalendar == "daily";
assert lib.all
  (
    name:
    lib.any (
      volume:
      volume.hostPath == "/mnt/SSD/agent-config"
      &&
        volume.containerPath
        == (if name == "syncthing" then "/var/syncthing/Sync/agent-config" else "/agent-config")
      && !volume.readOnly
      && volume.customPermissionScript == ":"
    ) serverone.nerdctl-containers.${name}.volumes
  )
  [
    "t3code"
    "syncthing"
  ];
assert serverone.nerdctl-containers.syncthing.uid == 5021;
assert lib.hasSuffix (
  " exec t3code /bin/nh clean user --elevation-strategy none --keep 5 --keep-since 7d --keep-one --max 107374182400"
) serverone.systemd.services.t3code-nix-gc.serviceConfig.ExecStart;
assert lib.assertMsg (lib.all
  (
    name:
    let
      service = serverone.systemd.services."nerdctl-${name}";
    in
    !(lib.elem "nerdctl-qbittorrent.service" (service.requires ++ service.bindsTo ++ service.partOf))
  )
  [
    "sonarr"
    "radarr"
  ]
) "Switching qBittorrent egress must not stop Sonarr or Radarr";
assert lib.elem "polpetta-raw-firewall.service" serverone.systemd.services.containerd.requires;
assert serverone.systemd.services.polpetta-raw-firewall.reloadIfChanged;
assert vps.systemd.services.edge-forwarding.restartIfChanged;
assert !vps.systemd.services.edge-forwarding.reloadIfChanged;
assert lib.all (exporter: exporter.listenAddress == "127.0.0.1") localExporters;
assert vps.services.prometheus.exporters.node.listenAddress == "10.100.0.1";
assert serverone.services.prometheus.alertmanager.listenAddress == "127.0.0.1";
assert !serverone.services.samba.openFirewall;
assert !serverone.services.samba-wsdd.openFirewall;
assert lib.elem 445 serverone.networking.firewall.interfaces.enp2s0.allowedTCPPorts;
pkgs.runCommand "server-security-policy-test" { } # sh
  ''
    touch "$out"
  ''
