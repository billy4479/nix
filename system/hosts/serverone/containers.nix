{
  config,
  lib,
  pkgs,
  ...
}:
let
  deniedExecContainers = [ ];
  allowedExecContainerConfigs = removeAttrs config.polpetta.containers deniedExecContainers;
  allowedExecContainers = lib.mapAttrs (_: container: container.uid) allowedExecContainerConfigs;
  allowedExecContainerEnvs = lib.mapAttrs (
    _: container:
    container.environment
    // {
      PATH = container.environment.PATH or "/bin:/usr/bin";
      TZ = config.time.timeZone;
    }
    // lib.optionalAttrs container.hostNixDaemon {
      NIX_REMOTE = "daemon";
    }
  ) allowedExecContainerConfigs;
  allowedExecContainerEnvFiles = lib.mapAttrs (
    _: container: container.environmentFiles
  ) allowedExecContainerConfigs;
  safeExecCapabilities = [ "CAP_NET_BIND_SERVICE" ];
  execInContainer = pkgs.callPackage ../../../containers/exec-in-container {
    allowedContainers = allowedExecContainers;
    containerEnvs = allowedExecContainerEnvs;
    containerEnvFiles = allowedExecContainerEnvFiles;
  };
  rawFirewallRemoval =
    pkgs.writeText "remove-polpetta-raw.nft" # nftables
      ''
        destroy table inet polpetta_raw
        destroy table bridge polpetta_raw
      '';
in
{
  imports = [
    ../../../containers/module.nix

    ../../../containers/certbot.nix
    ../../../containers/nginx

    ../../../services/services
  ];

  environment.systemPackages = [
    execInContainer
  ];

  assertions = [
    {
      assertion = lib.all (name: builtins.hasAttr name config.polpetta.containers) deniedExecContainers;
      message = "Every denied exec container must exist in polpetta.containers.";
    }
    {
      assertion = lib.all (name: builtins.match "[a-zA-Z0-9][a-zA-Z0-9_.-]*" name != null) (
        builtins.attrNames allowedExecContainers
      );
      message = "Container names exposed by exec-in-container must be valid service names.";
    }
    {
      assertion = lib.all (uid: uid > 0 && uid <= 2147483647) (builtins.attrValues allowedExecContainers);
      message = "Container UIDs exposed by exec-in-container must be positive signed 32-bit integers.";
    }
    {
      assertion = lib.all (container: container.runByUser) (
        builtins.attrValues allowedExecContainerConfigs
      );
      message = "Containers exposed by exec-in-container must run as their configured non-root user.";
    }
    {
      assertion = lib.all (container: container.noNewPrivileges) (
        builtins.attrValues allowedExecContainerConfigs
      );
      message = "Containers exposed by exec-in-container must set no-new-privileges.";
    }
    {
      assertion = lib.all (
        container: lib.subtractLists safeExecCapabilities container.capabilities == [ ]
      ) (builtins.attrValues allowedExecContainerConfigs);
      message = "Containers with privilege-changing capabilities must be denied exec-in-container access.";
    }
    {
      assertion = lib.all (files: lib.all (path: lib.hasPrefix "/" (toString path)) files) (
        builtins.attrValues allowedExecContainerEnvFiles
      );
      message = "Container environmentFiles exposed to exec-in-container must be absolute paths.";
    }
  ];

  system.build.execInContainer = execInContainer;

  security.sudo.extraRules = [
    {
      users = [ "billy" ];
      commands = [
        {
          command = "/run/current-system/sw/bin/exec-in-container";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  # Keep the independent raw-port policy installed across ordinary firewall
  # reloads. Every container unit requires this service so it fails closed
  # before any workload starts; reloading atomically replaces both nft tables.
  systemd.services.polpetta-raw-firewall = {
    description = "Isolate declared container raw endpoints";
    wantedBy = [ "multi-user.target" ];
    after = [ "nftables.service" ];
    requires = [ "nftables.service" ];
    before = [ "all-containers.target" ];
    reloadIfChanged = true;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.nftables}/bin/nft -f ${config.polpetta.generated.rawFirewallFile}";
      ExecReload = "${pkgs.nftables}/bin/nft -f ${config.polpetta.generated.rawFirewallFile}";
      ExecStop = "${pkgs.nftables}/bin/nft -f ${rawFirewallRemoval}";
    };
  };
}
