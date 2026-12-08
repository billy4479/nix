{
  pkgs,
  serverone,
  vps,
}:
let
  inherit (pkgs) lib;
  # Check every sops file consumed at container startup so secret-backed mounts
  # cannot silently omit restarts on rotation.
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
  failedAssertions = lib.filter (a: !a.assertion) serverone.assertions;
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
assert lib.assertMsg (failedAssertions == [ ]) (
  lib.concatMapStringsSep "\n" (a: a.message) failedAssertions
);
assert lib.elem "polpetta-raw-firewall.service" serverone.systemd.services.containerd.requires;
assert lib.all (exporter: exporter.listenAddress == "127.0.0.1") localExporters;
assert vps.services.prometheus.exporters.node.listenAddress == "10.100.0.1";
assert serverone.services.prometheus.alertmanager.listenAddress == "127.0.0.1";
assert !serverone.services.samba.openFirewall;
assert !serverone.services.samba-wsdd.openFirewall;
pkgs.runCommand "server-security-policy-test" { } # sh
  ''
    touch "$out"
  ''
