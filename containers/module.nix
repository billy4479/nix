{
  config,
  lib,
  pkgs,
  ...
}:
let
  containerSubmodule = import ./container-options.nix { inherit lib; };

  imageRoots = lib.mapAttrs (
    name: container: pkgs.callPackage ./image-root.nix { inherit name container; }
  ) config.nerdctl-containers;

  duplicates =
    list: lib.attrNames (lib.filterAttrs (_: v: lib.length v > 1) (lib.groupBy (x: x) list));

  duplicateIds = duplicates (
    map toString (lib.mapAttrsToList (_: container: container.id) config.nerdctl-containers)
  );

  managedExtraOptionPrefixes = [
    "--cap-add"
    "--cap-drop"
    "--privileged"
    "--security-opt"
    "--read-only"
    "--memory"
    "--cpus"
    "--tmpfs"
    "--user"
    "--dns"
    "--net"
    "--network"
    "--ip"
  ];

  isManagedExtraOption =
    flag:
    lib.any (
      prefix: flag == prefix || lib.hasPrefix "${prefix}=" flag || lib.hasPrefix "${prefix} " flag
    ) managedExtraOptionPrefixes;

  disallowedExtraOptions = lib.concatLists (
    lib.mapAttrsToList (
      name: container:
      map (flag: "${name}: ${flag}") (lib.filter isManagedExtraOption container.extraOptions)
    ) config.nerdctl-containers
  );

  tiniEntrypoints = lib.attrNames (
    lib.filterAttrs (
      _: container: lib.any (arg: builtins.match "(.*/)?tini" arg != null) container.entrypoint
    ) config.nerdctl-containers
  );

  missingDependencies = lib.concatLists (
    lib.mapAttrsToList (
      name: container:
      map (dep: "${name} -> ${dep}") (
        lib.filter (dep: !(config.nerdctl-containers ? ${dep})) container.dependsOn
      )
    ) config.nerdctl-containers
  );

  makeContainer =
    name: cfg:
    assert (!cfg.privateNixStore.enable || cfg.privateNixStore.hostPath != null);
    assert (!cfg.privateNixStore.enable || cfg.privateNixStore.seedPackages != [ ]);
    let
      ip = "10.0.1.${toString cfg.id}";
      uidInt = cfg.uid;
      uid = toString uidInt;
      gid = "5000";

      privateNixStoreVolume = lib.optional cfg.privateNixStore.enable {
        hostPath = "${cfg.privateNixStore.hostPath}/nix";
        containerPath = "/nix";
        customPermissionScript = ":";
      };
      volumes = cfg.volumes ++ privateNixStoreVolume;

      nerdctl = lib.getExe pkgs.nerdctl;
      ctr = lib.getExe' pkgs.containerd "ctr";

      # Volume creation
      setfacl = lib.getExe' pkgs.acl "setfacl";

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

      # Image Logic
      tag = "nix-local";
      imageName = "${name}:${tag}";
      nixImage = config.system.build.containerImages.${name};

      namespace = "default";
      address = "/run/containerd/containerd.sock";

      loadToContainerd = nixImage.copyToContainerd {
        inherit namespace address;
      };

      # Flags Construction
      volumeFlags = map (
        v: "-v \"${v.hostPath}:${v.containerPath}:${if v.readOnly or false then "ro" else "rw"}\""
      ) volumes;

      tmpfsFlags = map (t: "--tmpfs ${t}") cfg.tmpfs;
      envFlags = lib.mapAttrsToList (n: v: "-e ${n}=\"${v}\"") (
        cfg.environment
        // {
          "TZ" = config.time.timeZone;
        }
      );
      envFileFlags = map (f: "--env-file \"${f}\"") cfg.environmentFiles;
      labelFlags = lib.mapAttrsToList (n: v: "-l ${n}=\"${v}\"") cfg.labels;
      portFlags = map (p: "-p ${p}") cfg.ports;
      capabilityFlags = map (capability: "--cap-add=${capability}") cfg.capabilities;
      memoryFlags = lib.optional (cfg.memory != null) "--memory ${cfg.memory}";
      cpuFlags = lib.optional (cfg.cpus != null) "--cpus ${toString cfg.cpus}";
      cmdFlag = lib.strings.concatMapStringsSep " " (x: "\"${x}\"") cfg.cmd;

      allFlags = lib.flatten (
        [
          "--snapshotter nix"
          "--address ${address}"
          "--namespace ${namespace}"
          "run"
          "--name ${name}"
          "--rm"
          "--pull never"
          # "--log-driver=journald"
          "--net=nerdctl-bridge"
          "--ip=${ip}"
          "--cap-drop=ALL"
          volumeFlags
          tmpfsFlags
          envFlags
          envFileFlags
          labelFlags
          portFlags
          capabilityFlags
          memoryFlags
          cpuFlags
          cfg.extraOptions
        ]
        ++ lib.optional cfg.runByUser "--user ${uid}:${gid}"
        ++ lib.optional cfg.noNewPrivileges "--security-opt=no-new-privileges"
        ++ lib.optional cfg.readOnlyRootfs "--read-only"
        ++ lib.optional (cfg.dns != null) "--dns=${cfg.dns}"
        ++ lib.optional (cfg.workingDirectory != null) "--workdir \"${cfg.workingDirectory}\""
        ++ [
          imageName
        ]
        ++ lib.optional (cmdFlag != "") cmdFlag
      );

      # Dependencies
      bind9Dns = lib.optionalString (
        config.nerdctl-containers ? bind9
      ) "10.0.1.${toString config.nerdctl-containers.bind9.id}";
      inferredDependencies =
        lib.optional (name != "bind9" && bind9Dns != "" && cfg.dns == bind9Dns) "bind9"
        ++ lib.optional (name != "nginx" && cfg.useNginx && config.nerdctl-containers ? nginx) "nginx";
      dependencies = map (x: "nerdctl-${x}.service") (lib.unique (cfg.dependsOn ++ inferredDependencies));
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

      systemd.services."nerdctl-${name}" = {
        after = [
          "network-online.target"
          "containerd.service"
          "nix-snapshotter.service"
        ]
        ++ dependencies;

        requires = [
          "network-online.target"
          "containerd.service"
          "nix-snapshotter.service"
        ]
        ++ dependencies;
        partOf = [ "all-containers.target" ];
        wantedBy = [ "all-containers.target" ];

        path = [ (if config.networking.nftables.enable then pkgs.nftables else pkgs.iptables) ];

        preStart =
          let
            volumeDirScriptApplied = volumeDirScript {
              inherit uid gid;
              inherit volumes;
            };
            privateNixStoreInit = lib.optionalString cfg.privateNixStore.enable (
              let
                nix = lib.getExe pkgs.nix;
                nixStore = lib.getExe' pkgs.nix "nix-store";
                # /nix is hidden by the private store, including the paths
                # referenced by the default root files and Tini entrypoint.
                seedPaths = map toString (cfg.privateNixStore.seedPackages ++ [ imageRoots.${name} ]);
                seedArgs = lib.escapeShellArgs seedPaths;
                wipeAboveGib = cfg.privateNixStore.wipeAboveGib;
                wipeTool = pkgs.callPackage ./private-store-wipe { };
                wipeStore = lib.optionalString (wipeAboveGib != null) (
                  # sh
                  ''
                    ${lib.getExe wipeTool} "$privateStoreRoot" ${toString wipeAboveGib}
                  ''
                );
              in
              # sh
              ''
                privateStoreRoot=${lib.escapeShellArg cfg.privateNixStore.hostPath}
                privateStoreUrl="local?root=$privateStoreRoot&require-sigs=false"

                ${wipeStore}

                mkdir -p \
                  "$privateStoreRoot/nix/store" \
                  "$privateStoreRoot/nix/var/log/nix" \
                  "$privateStoreRoot/nix/var/nix/gcroots"

                # Store paths must not inherit the host application's admin ACL;
                # Nix rejects build outputs writable by users other than the owner.
                ${setfacl} -b -k \
                  "$privateStoreRoot" \
                  "$privateStoreRoot/nix" \
                  "$privateStoreRoot/nix/store"
                ${setfacl} -R -b -k "$privateStoreRoot/nix/var"
                chmod g-s \
                  "$privateStoreRoot" \
                  "$privateStoreRoot/nix" \
                  "$privateStoreRoot/nix/store"
                chmod -R g-s "$privateStoreRoot/nix/var"

                echo "Copying the ${name} runtime closure into its private Nix store"
                ${nix} --extra-experimental-features "nix-command flakes" \
                  copy --to "$privateStoreUrl" ${seedArgs}

                seedNumber=0
                for seedPath in ${seedArgs}; do
                  seedNumber=$((seedNumber + 1))
                  rootLink="$privateStoreRoot/nix/var/nix/gcroots/container-seed-$seedNumber"
                  rm -f "$rootLink"
                  ${nixStore} --store "$privateStoreUrl" \
                    --add-root "$rootLink" --realise "$seedPath" >/dev/null
                done

                # This is a single-user store. Its owner must be able to remove
                # obsolete paths during GC as well as add newly built paths.
                # `nix copy` above runs as root, so fix up only what it may have
                # touched rather than rewriting ownership of the whole store on
                # every start: the store directory itself, which Nix re-owns to
                # root:nixbld whenever root opens the store, and the top-level
                # entries a copy may have created.
                chown ${uid}:${gid} "$privateStoreRoot/nix/store"
                find "$privateStoreRoot/nix/store" -mindepth 1 -maxdepth 1 \
                  ! -user ${uid} -print0 |
                  xargs -r -0 chown -R ${uid}:${gid}
                chown -R ${uid}:${gid} \
                  "$privateStoreRoot/nix/var/log/nix" \
                  "$privateStoreRoot/nix/var/nix"
              ''
            );
          in
          # sh
          ''
            ${volumeDirScriptApplied}
            ${nerdctl} stop ${name} 2>/dev/null >/dev/null || true
            ${nerdctl} rm ${name} 2>/dev/null >/dev/null || true

            ${privateNixStoreInit}

            loadedImageMarker="$STATE_DIRECTORY/loaded-image"
            loaded_image=$(cat "$loadedImageMarker" 2>/dev/null || true)
            image_changed=false
            image_missing=false

            if [ "$loaded_image" != "${nixImage}" ]; then
              image_changed=true
            fi

            if ! ${ctr} --address ${address} --namespace ${namespace} images inspect ${imageName} >/dev/null 2>/dev/null; then
              image_missing=true
            fi

            if [ "$image_changed" = true ] || [ "$image_missing" = true ]; then
              echo "Loading image ${imageName} from ${nixImage} since image_changed=$image_changed and image_missing=$image_missing"
              ${nerdctl} --address ${address} --namespace ${namespace} rmi ${imageName} || true
              ${loadToContainerd}/bin/copy-to-containerd
              printf '%s\n' "${nixImage}" >"$loadedImageMarker"
            else
              echo "Image ${imageName} is already loaded from ${nixImage}"
            fi

            ${cfg.extraPreStart}
          '';

        script = ''
          exec ${nerdctl} \
            ${lib.concatStringsSep " \\\n  " allFlags}
        '';

        postStop = # sh
          ''
            ${nerdctl} --address ${address} --namespace ${namespace} rm -f ${name} 2>/dev/null >/dev/null || true
          '';

        serviceConfig = {
          Restart = "always";
          RestartSec = "30s";
          Slice = "all-containers.slice";
          StateDirectory = "nerdctl-containers/${name}";
          ExecStop =
            "-${nerdctl} --address ${address} --namespace ${namespace} stop"
            + lib.optionalString (cfg.stopTimeout != null) " -t ${toString cfg.stopTimeout}"
            + " ${name}";
        }
        // lib.optionalAttrs (cfg.stopTimeout != null) {
          # Two seconds buffer to give some time to nerdctl to send sigkill
          TimeoutStopSec = toString (cfg.stopTimeout + 2) + "s";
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
  options.nerdctl-containers = lib.mkOption {
    description = "Attribute set of nerdctl containers to create.";
    default = { };
    type = lib.types.attrsOf containerSubmodule;
  };

  config = lib.mkIf (config.nerdctl-containers != { }) (
    let
      containerConfigs = lib.mapAttrsToList makeContainer config.nerdctl-containers;
    in
    {
      system.build.containerImages = lib.mapAttrs (
        name: container:
        pkgs.nix-snapshotter.buildImage {
          inherit name;
          tag = "nix-local";
          copyToRoot = [ imageRoots.${name} ];
          config.entrypoint = [
            "${pkgs.tini}/bin/tini"
            "--"
          ]
          ++ container.entrypoint;
        }
      ) config.nerdctl-containers;

      assertions = [
        {
          assertion = duplicateIds == [ ];
          message = "nerdctl-containers: duplicate container IDs (they map to duplicate IPs 10.0.1.<id>): ${lib.concatStringsSep ", " duplicateIds}";
        }
        {
          assertion = disallowedExtraOptions == [ ];
          message = "nerdctl-containers: use dedicated module options instead of extraOptions for managed security/resource/network flags: ${lib.concatStringsSep ", " disallowedExtraOptions}";
        }
        {
          assertion = tiniEntrypoints == [ ];
          message = "nerdctl-containers: do not include tini in entrypoint (the module prepends tini -- automatically): ${lib.concatStringsSep ", " tiniEntrypoints}";
        }
        {
          assertion = missingDependencies == [ ];
          message = "nerdctl-containers: dependsOn references unknown containers: ${lib.concatStringsSep ", " missingDependencies}";
        }
      ];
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
            slices.all-containers = {
              description = "Slice for all nerdctl containers";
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
