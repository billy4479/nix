{
  config,
  lib,
  pkgs,
  ...
}:
let
  containerSubmodule = import ./container-options.nix { inherit lib; };
  containers = config.polpetta.containers;
  containerRun = pkgs.callPackage ./container-run { };
  bridgeName = "containers0";

  imageRoots = lib.mapAttrs (
    name: container: pkgs.callPackage ./image-root.nix { inherit name container; }
  ) containers;

  duplicates =
    list: lib.attrNames (lib.filterAttrs (_: v: lib.length v > 1) (lib.groupBy (x: x) list));

  duplicateIds = duplicates (
    map toString (lib.mapAttrsToList (_: container: container.id) containers)
  );

  tiniEntrypoints = lib.attrNames (
    lib.filterAttrs (
      _: container: lib.any (arg: builtins.match "(.*/)?tini" arg != null) container.entrypoint
    ) containers
  );

  missingDependencies = lib.concatLists (
    lib.mapAttrsToList (
      name: container:
      map (dep: "${name} -> ${dep}") (lib.filter (dep: !(containers ? ${dep})) container.dependsOn)
    ) containers
  );

  parsePort =
    name: ip: spec:
    let
      m = builtins.match "([0-9]+):([0-9]+)/(tcp|udp)" spec;
    in
    {
      inherit name ip;
      hostPort = builtins.elemAt m 0;
      containerPort = builtins.elemAt m 1;
      proto = builtins.elemAt m 2;
      key = "${builtins.elemAt m 2}/${builtins.elemAt m 0}";
    };

  publishedPorts = lib.concatLists (
    lib.mapAttrsToList (
      name: cfg: map (parsePort name "10.0.1.${toString cfg.id}") cfg.ports
    ) containers
  );

  duplicatePublishedPorts = duplicates (map (p: p.key) publishedPorts);

  portmapNftables =
    let
      preroutingRules = lib.concatMapStringsSep "\n" (
        p:
        "    fib daddr type local ip daddr != 10.0.1.0/24 ${p.proto} dport ${p.hostPort} dnat ip to ${p.ip}:${p.containerPort}"
      ) publishedPorts;
      outputRules = lib.concatMapStringsSep "\n" (
        p:
        "    fib daddr type local ip daddr != 10.0.1.0/24 ip daddr != 127.0.0.53 ip daddr != 127.0.0.54 ${p.proto} dport ${p.hostPort} dnat ip to ${p.ip}:${p.containerPort}"
      ) publishedPorts;
    in
    # nftables
    ''
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
      ${preroutingRules}
      }

      chain output {
        type nat hook output priority -100; policy accept;
      ${outputRules}
      }

      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        # Localhost -> container DNAT and container-to-host-port hairpin.
        ip saddr 127.0.0.0/8 oifname "${bridgeName}" masquerade
        iifname "${bridgeName}" oifname "${bridgeName}" ip saddr 10.0.1.0/24 ip daddr 10.0.1.0/24 ct status dnat masquerade
      }
    '';

  toSystemdMemory =
    mem:
    let
      len = builtins.stringLength mem;
      last = builtins.substring (len - 1) 1 mem;
      prefix = builtins.substring 0 (len - 1) mem;
      suffixMap = {
        b = "B";
        k = "K";
        m = "M";
        g = "G";
        B = "B";
        K = "K";
        M = "M";
        G = "G";
      };
    in
    if suffixMap ? ${last} then "${prefix}${suffixMap.${last}}" else mem;

  toSystemdCpuQuota = cpus: "${toString (builtins.floor (cpus * 100))}%";

  makeContainer =
    name: cfg:
    let
      ip = "10.0.1.${toString cfg.id}";
      uidInt = cfg.uid;
      uid = toString uidInt;
      gid = "5000";
      vethHost = "veth-${toString cfg.id}";

      setfacl = lib.getExe' pkgs.acl "setfacl";
      ipBin = lib.getExe' pkgs.iproute2 "ip";
      sysctlBin = lib.getExe' pkgs.procps "sysctl";

      volumeDirScript =
        {
          uid,
          gid,
          volumes,
        }:
        lib.strings.concatMapStringsSep "\n" (
          v:
          if v.readOnly or false then
            ""
          else
            let
              actualPermissionScript =
                if v.customPermissionScript != null then
                  v.customPermissionScript
                else
                  # sh
                  ''
                    currentPerm=$(stat -c %u:%g "${v.hostPath}")
                    echo "Current permissions of ${v.hostPath}: $currentPerm"
                    if [ "$currentPerm" != "${uid}:${gid}" ]; then
                      echo "Changing permissions for ${v.hostPath}"
                      chown -R ${uid}:${gid} "${v.hostPath}"
                      ${setfacl} -R -m d:g:admin:rwX,g:admin:rwX "${v.hostPath}"
                    else
                      echo "Permissions for ${v.hostPath} are good"
                    fi
                  '';
            in
            # sh
            ''
              mkdir -p "${v.hostPath}"

              ${actualPermissionScript}
            ''
        ) volumes;

      # Embedding all container definitions in a manifest preserves Nix string
      # context for every referenced store path (imageRoot, entrypoint, cmd,
      # environment, and store-backed volumes).
      closureManifest = pkgs.writeText "${name}-closure-roots" (
        builtins.toJSON {
          imageRoot = imageRoots.${name};
          inherit (cfg)
            entrypoint
            cmd
            environment
            volumes
            ;
        }
      );
      closure = pkgs.closureInfo { rootPaths = [ closureManifest ]; };

      resolvConf = lib.optionalString (cfg.dns != null) (
        toString (pkgs.writeText "${name}-resolv.conf" "nameserver ${cfg.dns}\n")
      );

      launcherConfig = pkgs.writeText "${name}-container-run.conf" (
        lib.concatStringsSep "\n" (
          [
            "NAME\t${name}"
            "IMAGE_ROOT\t${imageRoots.${name}}"
          ]
          ++ (
            if cfg.hostNixDaemon then [ "HOST_NIX_DAEMON\t1" ] else [ "CLOSURE_FILE\t${closure}/store-paths" ]
          )
          ++ [
            "WORKDIR\t${if cfg.workingDirectory != null then cfg.workingDirectory else "/"}"
            "PATH\t${cfg.environment.PATH or "/bin:/usr/bin"}"
            "NO_NEW_PRIVILEGES\t${if cfg.noNewPrivileges then "1" else "0"}"
            "SHM_SIZE\t${cfg.shmSize}"
          ]
          ++ lib.optionals cfg.runByUser [
            "UID\t${uid}"
            "GID\t${gid}"
          ]
          ++ lib.optional (cfg.dns != null) "RESOLV_CONF\t${resolvConf}"
          ++ map (cap: "CAP\t${cap}") cfg.capabilities
          ++ map (t: "TMPFS\t${t}") cfg.tmpfs
          ++ map (
            v: "VOLUME\t${if v.readOnly then "ro" else "rw"}\t${v.hostPath}\t${v.containerPath}"
          ) cfg.volumes
          ++ map (d: "DEVICE\t${d}") cfg.devices
          ++ map (arg: "ARG\t${arg}") (cfg.entrypoint ++ cfg.cmd)
        )
        + "\n"
      );

      sysctlLines = lib.concatStringsSep "\n" (
        lib.mapAttrsToList (
          k: v:
          "${ipBin} netns exec ${lib.escapeShellArg name} ${sysctlBin} -qw ${lib.escapeShellArg "${k}=${toString v}"}"
        ) cfg.netSysctls
      );

      bind9Dns = lib.optionalString (containers ? bind9) "10.0.1.${toString containers.bind9.id}";
      requiredDependencies = map (x: "${x}.service") (
        lib.unique (
          cfg.dependsOn ++ lib.optional (name != "bind9" && bind9Dns != "" && cfg.dns == bind9Dns) "bind9"
        )
      );
      wantedDependencies = lib.optional (
        name != "nginx" && cfg.useNginx && containers ? nginx
      ) "nginx.service";
      hasDevices = cfg.devices != [ ];
    in
    {
      users.users."container-${uid}" = {
        isSystemUser = true;
        name = "container-${uid}";
        uid = uidInt;
        group = "containers";
        description = "User for container UID ${uid}";
        createHome = false;
      };

      systemd.services."netns-${name}" = {
        description = "Network namespace for container ${name} (${ip})";
        after = [
          "network-pre.target"
        ]
        ++ (
          if config.networking.useNetworkd then
            [
              "systemd-networkd.service"
              "sys-subsystem-net-devices-${bridgeName}.device"
            ]
          else
            [
              "${bridgeName}-netdev.service"
              "network-addresses-${bridgeName}.service"
            ]
        );
        wants = lib.optional config.networking.useNetworkd "systemd-networkd.service";
        requires =
          if config.networking.useNetworkd then
            [ "sys-subsystem-net-devices-${bridgeName}.device" ]
          else
            [
              "${bridgeName}-netdev.service"
              "network-addresses-${bridgeName}.service"
            ];
        partOf = [ "all-containers.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = # sh
          ''
            set -euo pipefail
            ${ipBin} link del ${vethHost} 2>/dev/null || true
            ${ipBin} netns del ${lib.escapeShellArg name} 2>/dev/null || true

            ${ipBin} netns add ${lib.escapeShellArg name}
            ${ipBin} link add ${vethHost} type veth peer name eth0 netns ${lib.escapeShellArg name}
            ${ipBin} link set ${vethHost} master ${bridgeName} up
            ${ipBin} -n ${lib.escapeShellArg name} link set lo up
            ${ipBin} -n ${lib.escapeShellArg name} addr add ${ip}/24 dev eth0
            ${lib.optionalString (
              cfg.mtu != null
            ) "${ipBin} -n ${lib.escapeShellArg name} link set eth0 mtu ${toString cfg.mtu}"}
            ${ipBin} -n ${lib.escapeShellArg name} link set eth0 up
            ${ipBin} -n ${lib.escapeShellArg name} route add default via 10.0.1.1
            ${ipBin} -n ${lib.escapeShellArg name} route add 100.64.0.0/10 via 10.0.1.1 mtu lock 1280
            ${sysctlLines}
          '';
        postStop = # sh
          ''
            ${ipBin} link del ${vethHost} 2>/dev/null || true
            ${ipBin} netns del ${lib.escapeShellArg name} 2>/dev/null || true
          '';
      };

      systemd.services.${name} = {
        description = "Sandboxed service ${name}";
        after = [
          "network-online.target"
          "netns-${name}.service"
        ]
        ++ lib.optional (config.systemd.services ? polpetta-raw-firewall) "polpetta-raw-firewall.service"
        ++ requiredDependencies
        ++ wantedDependencies;

        requires = [
          "network-online.target"
          "netns-${name}.service"
        ]
        ++ lib.optional (config.systemd.services ? polpetta-raw-firewall) "polpetta-raw-firewall.service"
        ++ requiredDependencies;

        wants = wantedDependencies;

        bindsTo = [ "netns-${name}.service" ];
        partOf = [ "all-containers.target" ];
        wantedBy = [ "all-containers.target" ];

        environment =
          (builtins.removeAttrs cfg.environment [ "PATH" ])
          // {
            TZ = config.time.timeZone;
          }
          // lib.optionalAttrs cfg.hostNixDaemon {
            NIX_REMOTE = "daemon";
          };

        preStart = # sh
          ''
            ${volumeDirScript {
              inherit uid gid;
              inherit (cfg) volumes;
            }}
            ${cfg.extraPreStart}
          '';

        serviceConfig = {
          ExecStart = "${lib.getExe containerRun} ${launcherConfig}";
          NetworkNamespacePath = "/run/netns/${name}";
          PrivateMounts = true;
          PrivateIPC = true;
          PrivateDevices = !hasDevices;
          ProtectProc = "invisible";
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          LockPersonality = true;
          RestrictNamespaces = "uts";
          KillMode = "control-group";
          Restart = "always";
          RestartSec = "30s";
          Slice = "all-containers.slice";
        }
        // lib.optionalAttrs hasDevices {
          DevicePolicy = "closed";
          DeviceAllow = [
            "/dev/null rw"
            "/dev/zero rw"
            "/dev/full rw"
            "/dev/random r"
            "/dev/urandom r"
            "/dev/tty rw"
            "/dev/pts rw"
            "char-pts rw"
          ]
          ++ map (d: "${d} rw") cfg.devices
          ++ lib.optional (lib.elem "/dev/dri" cfg.devices) "char-drm rw";
        }
        // lib.optionalAttrs (cfg.environmentFiles != [ ]) {
          EnvironmentFile = cfg.environmentFiles;
        }
        // lib.optionalAttrs (cfg.memory != null) {
          MemoryMax = toSystemdMemory cfg.memory;
        }
        // lib.optionalAttrs (cfg.cpus != null) {
          CPUQuota = toSystemdCpuQuota cfg.cpus;
        }
        // lib.optionalAttrs (cfg.pidsLimit != null) {
          TasksMax = cfg.pidsLimit;
        }
        // lib.optionalAttrs (cfg.nofileLimit != null) {
          LimitNOFILE = cfg.nofileLimit;
        }
        // lib.optionalAttrs (cfg.stopTimeout != null) {
          TimeoutStopSec = "${toString cfg.stopTimeout}s";
        }
        // lib.optionalAttrs (cfg.startTimeout != null) {
          TimeoutStartSec = "${toString cfg.startTimeout}s";
        };

        unitConfig = {
          StartLimitIntervalSec = "10min";
          StartLimitBurst = 5;
        };
      };
    };
in
{
  options.polpetta = {
    containers = lib.mkOption {
      description = "Attribute set of sandboxed systemd containers to create.";
      default = { };
      type = lib.types.attrsOf containerSubmodule;
    };

    generated.portmapNftables = lib.mkOption {
      type = lib.types.lines;
      readOnly = true;
      description = "Generated nftables chains for host port publications.";
    };
  };

  config = lib.mkIf (containers != { }) (
    let
      containerConfigs = lib.mapAttrsToList makeContainer containers;
    in
    {
      polpetta.generated.portmapNftables = portmapNftables;
      system.build.containerRun = containerRun;

      assertions = [
        {
          assertion = duplicateIds == [ ];
          message = "polpetta.containers: duplicate container IDs (they map to duplicate IPs 10.0.1.<id>): ${lib.concatStringsSep ", " duplicateIds}";
        }
        {
          assertion = duplicatePublishedPorts == [ ];
          message = "polpetta.containers: duplicate published host ports: ${lib.concatStringsSep ", " duplicatePublishedPorts}";
        }
        {
          assertion = tiniEntrypoints == [ ];
          message = "polpetta.containers: do not include tini in entrypoint (host PID 1 reaps orphans): ${lib.concatStringsSep ", " tiniEntrypoints}";
        }
        {
          assertion = missingDependencies == [ ];
          message = "polpetta.containers: dependsOn references unknown containers: ${lib.concatStringsSep ", " missingDependencies}";
        }
      ];

      networking.bridges.${bridgeName}.interfaces = [ ];
      networking.interfaces.${bridgeName}.ipv4.addresses = [
        {
          address = "10.0.1.1";
          prefixLength = 24;
        }
      ];
      # Allow localhost -> container DNAT replies and hairpin traffic on the bridge.
      boot.kernel.sysctl."net.ipv4.conf.${bridgeName}.route_localnet" = 1;

      users = lib.mkMerge (
        map (c: c.users) containerConfigs
        ++ [
          {
            groups.containers.gid = 5000;
          }
        ]
      );

      systemd = lib.mkMerge (
        map (c: c.systemd) containerConfigs
        ++ [
          {
            network.networks."40-${bridgeName}" = lib.mkIf config.networking.useNetworkd {
              networkConfig.ConfigureWithoutCarrier = true;
              linkConfig.RequiredForOnline = "no";
            };
            slices.all-containers = {
              description = "Slice for all sandboxed containers";
            };
            targets.all-containers = {
              wantedBy = [ "multi-user.target" ];
            };
          }
        ]
      );
    }
  );
}
