{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "containers-runtime";

  nodes.machine =
    { config, lib, ... }:
    let
      execInContainer = pkgs.callPackage ../containers/exec-in-container {
        allowedContainers = lib.mapAttrs (_: c: c.uid) config.polpetta.containers;
        containerEnvs = lib.mapAttrs (
          _: c:
          c.environment
          // {
            PATH = c.environment.PATH or "/bin:/usr/bin";
          }
          // lib.optionalAttrs c.hostNixDaemon {
            NIX_REMOTE = "daemon";
          }
        ) config.polpetta.containers;
      };
    in
    {
      imports = [ ../containers/module.nix ];

      virtualisation.memorySize = 1536;
      virtualisation.cores = 2;

      # Host-only package that must NOT be visible inside closure-isolated containers.
      environment.systemPackages = [
        execInContainer
        pkgs.curl
        pkgs.hello
      ];

      users.groups.admin = { };

      networking.nftables = {
        enable = true;
        flushRuleset = false;
        tables.container-portmap = {
          family = "inet";
          content = config.polpetta.generated.portmapNftables;
        };
      };

      networking.firewall = {
        enable = true;
        filterForward = true;
        extraForwardRules = # nftables
          ''
            iifname "containers0" ip saddr 10.0.1.0/24 accept
          '';
      };

      nix.settings.experimental-features = [
        "nix-command"
        "flakes"
      ];

      polpetta.containers = {
        web = {
          id = 10;
          dns = null;
          capabilities = [ "CAP_NET_BIND_SERVICE" ];
          ports = [ "8080:80/tcp" ];
          entrypoint = [
            (lib.getExe pkgs.python3)
            "-m"
            "http.server"
            "80"
            "--bind"
            "0.0.0.0"
          ];
        };

        app = {
          id = 11;
          dns = null;
          environment = {
            HOME = "/data";
          };
          volumes = [
            {
              hostPath = "/var/lib/test-app-data";
              containerPath = "/data";
            }
          ];
          entrypoint = [ "/bin/sh" ];
          cmd = [
            "-c"
            "trap : TERM INT; sleep infinity & wait"
          ];
        };

        dev = {
          id = 12;
          dns = null;
          hostNixDaemon = true;
          copyToRoot = [
            pkgs.nix
            # Regression test: a buildEnv symlink at /etc/nix must not fail
            # HostDaemon bind-mounts of /etc/nix/{nix.conf,registry.json} or
            # break sibling entries in the same materialized directory.
            (pkgs.runCommand "dev-etc-nix" { } ''
              mkdir -p "$out/etc/nix"
              printf 'experimental-features = nix-command\n' >"$out/etc/nix/nix.conf"
              printf 'keep-me\n' >"$out/etc/nix/sibling.txt"
            '')
          ];
          entrypoint = [ "/bin/sh" ];
          cmd = [
            "-c"
            "trap : TERM INT; sleep infinity & wait"
          ];
        };
      };
    };

  testScript = ''
    machine.wait_for_unit("all-containers.target")
    machine.wait_for_unit("web.service")
    machine.wait_for_unit("app.service")
    machine.wait_for_unit("dev.service")

    # 1. CAP_NET_BIND_SERVICE + bridge IP + declarative nftables DNAT (localhost)
    machine.wait_until_succeeds("curl -fsS http://10.0.1.10:80/ >/dev/null")
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8080/ >/dev/null")

    # 2. exec-in-container runs as configured UID, preserves env, and enters UTS namespace
    assert machine.succeed("exec-in-container app id -u").strip() == "5011"
    assert machine.succeed("exec-in-container web id -u").strip() == "5010"
    assert machine.succeed("exec-in-container app sh -c 'printf %s \"$HOME\"'").strip() == "/data"
    assert machine.succeed("exec-in-container app uname -n").strip() == "app"
    assert machine.succeed("exec-in-container web uname -n").strip() == "web"

    # 3. All containers have a read-only rootfs; /tmp and volumes remain writable
    machine.fail("exec-in-container web touch /should-fail")
    machine.fail("exec-in-container app touch /should-fail")
    machine.succeed("exec-in-container app touch /tmp/ephemeral-ok")
    machine.succeed("exec-in-container app touch /data/persisted")
    machine.succeed("test -f /var/lib/test-app-data/persisted")

    # 4. /proc keeps non-PID system info (/proc/meminfo, /proc/cpuinfo) readable
    machine.succeed("exec-in-container app test -r /proc/meminfo")
    machine.succeed("exec-in-container app test -r /proc/cpuinfo")

    # 5. Closure-only /nix/store isolation: host-only pkgs.hello is invisible inside app
    hello_path = machine.succeed("readlink -f $(command -v hello)").strip()
    machine.fail(f"exec-in-container app test -e {hello_path}")

    # 6. hostNixDaemon container can talk to host nix-daemon as untrusted user
    #    and preserves sibling files in materialized buildEnv symlink dirs
    machine.succeed("exec-in-container dev /bin/nix store ping --store daemon")
    assert machine.succeed("exec-in-container dev cat /etc/nix/sibling.txt").strip() == "keep-me"
  '';
}
