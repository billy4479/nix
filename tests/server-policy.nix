{
  pkgs,
  domain,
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
        unit = "${name}.service";
        restarts = secret.restartUnits;
      }) (lib.filter (secret: lib.elem secret.path paths) rendered)
    ) serverone.polpetta.containers
  );
  failedAssertions = lib.filter (a: !a.assertion) serverone.assertions;
  localExporters = map (name: serverone.services.prometheus.exporters.${name}) [
    "node"
    "smartctl"
    "zfs"
    "nginx"
    "blackbox"
  ];
  python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
  bindConfig =
    (lib.findFirst (
      v: v.containerPath == "/etc/bind"
    ) (throw "Missing bind9:/etc/bind") serverone.polpetta.services.bind9.container.volumes).hostPath;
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
        pskSecret = "wireguard-${interface}-psk";
      in
      lib.elem unit host.sops.secrets.wireguard-key.restartUnits
      && (
        !(host.sops.secrets ? ${pskSecret}) || lib.elem unit host.sops.secrets.${pskSecret}.restartUnits
      )
    ) (builtins.attrNames host.networking.wireguard.interfaces)
  )
  [
    serverone
    vps
  ]
) "Every wireguard interface must restart on key or PSK rotation";
assert lib.assertMsg (failedAssertions == [ ]) (
  lib.concatMapStringsSep "\n" (a: a.message) failedAssertions
);
assert lib.assertMsg (lib.all
  (name: lib.elem "polpetta-raw-firewall.service" serverone.systemd.services.${name}.requires)
  (builtins.attrNames serverone.polpetta.containers)
) "Every container service must require polpetta-raw-firewall.service";
assert lib.assertMsg (lib.all
  (
    name:
    let
      sc = serverone.systemd.services.${name}.serviceConfig;
    in
    !(lib.hasPrefix "+" sc.ExecStart)
    && !(lib.hasPrefix "!" sc.ExecStart)
    && sc.ProtectProc == "invisible"
    && sc.ProtectKernelTunables
    && sc.LockPersonality
    && sc.RestrictNamespaces == "uts"
  )
  (builtins.attrNames serverone.polpetta.containers)
) "Every container service must run with systemd hardening active (no +/! ExecStart prefix)";
assert lib.all (exporter: exporter.listenAddress == "127.0.0.1") localExporters;
assert vps.services.prometheus.exporters.node.listenAddress == "10.100.0.1";
assert serverone.services.prometheus.alertmanager.listenAddress == "127.0.0.1";
assert lib.assertMsg
  (lib.elem "--cluster.listen-address=" serverone.services.prometheus.alertmanager.extraFlags)
  "Alertmanager cluster listener must be disabled";
assert !serverone.services.samba.openFirewall;
assert !serverone.services.samba-wsdd.openFirewall;
assert lib.assertMsg
  (lib.elem "--snat-subnet-routes=false" serverone.services.tailscale.extraSetFlags)
  "serverone tailscale must disable subnet-route SNAT so tsidp WhoIs sees real tailnet peers";
assert lib.assertMsg (
  !(lib.any (
    arg: lib.hasPrefix "-advertise-tags" arg || lib.hasPrefix "--advertise-tags" arg
  ) serverone.polpetta.services.tsidp.container.cmd)
) "tsidp must not pass -advertise-tags alongside a preauth key";
assert lib.assertMsg (
  serverone.polpetta.services.t3code.web.probe.path == "/.well-known/t3/environment"
) "t3code must probe /.well-known/t3/environment";
assert lib.assertMsg (
  let
    allCaches = import ../flake/caches.nix { cudaSupport = true; };
  in
  lib.all (url: lib.elem url serverone.nix.settings.substituters) allCaches.substituters
  && lib.all (
    key: lib.elem key serverone.nix.settings.trusted-public-keys
  ) allCaches.trusted-public-keys
) "serverone nix-daemon must enable all caches including CUDA for hostNixDaemon containers";
assert lib.assertMsg
  (lib.elem "derper-derp-cert-sync.service" vps.systemd.services.derper-derp.after)
  "derper-derp must start after derper-derp-cert-sync";
assert lib.assertMsg (lib.all
  (
    name:
    let
      egress = serverone.polpetta.containers.${name}.egress;
    in
    !egress.internet && !egress.tailnet
  )
  [
    "nginx"
    "postgresql"
    "immich-redis"
    "affine-valkey"
    "outline-valkey"
  ]
) "Reverse proxy and database/cache containers must not allow routed egress";
assert lib.assertMsg (lib.all (host: !(lib.hasSuffix ".internal.${domain}" host))
  serverone.polpetta.generated.rebindNames
) "rebindNames must not include legacy .internal.${domain} hosts";
pkgs.runCommand "server-security-policy-test"
  {
    nativeBuildInputs = [ pkgs.bind ];
  } # sh
  ''
    grep -F 'chain container_egress {' ${serverone.polpetta.generated.rawFirewallFile} >/dev/null
    grep -F 'jump container_egress' ${serverone.polpetta.generated.rawFirewallFile} >/dev/null
    grep -F 'limit rate 5/minute log prefix "polpetta-egress-drop: "' ${serverone.polpetta.generated.rawFirewallFile} >/dev/null
    grep -Fx 'counter drop' ${serverone.polpetta.generated.rawFirewallFile} >/dev/null

    if grep -F '.internal.${domain}' ${serverone.polpetta.generated.nginxVhostsFile}; then
      echo "nginx vhosts must not include legacy .internal.${domain} hosts" >&2
      exit 1
    fi

    for view in lan wg; do
      named-checkzone -D "internal.${domain}" "${bindConfig}/$view-internal.zone" > "$view-internal.canonical"
      grep -E '^internal\.${domain}\.\s+60\s+IN\s+A\s+' "$view-internal.canonical" >/dev/null
      grep -E '^ns\.internal\.${domain}\.\s+60\s+IN\s+A\s+' "$view-internal.canonical" >/dev/null
      grep -E '^\*\.internal\.${domain}\.\s+60\s+IN\s+A\s+' "$view-internal.canonical" >/dev/null
      if grep -E '^[^[:space:]]+\.internal\.${domain}\.' "$view-internal.canonical" | grep -vE '^(\*|ns)\.internal\.${domain}\.'; then
        echo "unexpected child record in $view-internal.zone" >&2
        exit 1
      fi
    done

    ${python}/bin/python3 - ${../services/services/headscale/headscale.yaml} ${../services/services/postgresql/pg_hba.conf} <<'PY'
    import sys
    import yaml

    headscale_path, pg_hba_path = sys.argv[1], sys.argv[2]

    with open(headscale_path, encoding="utf-8") as f:
        headscale = yaml.safe_load(f)
    assert headscale["derp"]["server"]["enabled"] is False, "headscale embedded DERP must stay disabled"
    assert not headscale.get("oidc"), "headscale own oidc block must stay disabled"

    with open(pg_hba_path, encoding="utf-8") as f:
        for lineno, raw in enumerate(f, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            fields = line.split()
            conn_type = fields[0]
            if conn_type == "local":
                continue
            assert conn_type == "host", f"pg_hba.conf:{lineno}: unexpected connection type {conn_type}"
            _, db, user, addr, method = fields[:5]
            assert method != "trust", f"pg_hba.conf:{lineno}: trust auth is forbidden"
            if method == "reject":
                continue
            assert user != "postgres", f"pg_hba.conf:{lineno}: superuser network auth is forbidden"
            assert addr.endswith("/32"), f"pg_hba.conf:{lineno}: network rule must target a /32 container IP"
            assert method == "scram-sha-256", f"pg_hba.conf:{lineno}: expected scram-sha-256, got {method}"
    PY
    touch "$out"
  ''
