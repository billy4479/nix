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
      environment.etc."nix/nix.custom.conf".text = "warn-dirty = false\n";

      polpetta.containers = {
        nginx = {
          id = 6;
          dns = null;
          capabilities = [ "CAP_NET_BIND_SERVICE" ];
          entrypoint = [ (lib.getExe pkgs.nginx) ];
          cmd = [
            "-e"
            "stderr"
            "-g"
            "daemon off;"
          ];
          volumes = [
            {
              hostPath = toString (
                pkgs.writeText "test-nginx.conf" # nginx
                  ''
                    worker_processes 1;
                    pid /tmp/nginx.pid;
                    error_log stderr warn;
                    events {}
                    http {
                      client_body_temp_path /tmp/client_temp;
                      proxy_temp_path /tmp/proxy_temp;
                      fastcgi_temp_path /tmp/fastcgi_temp;
                      uwsgi_temp_path /tmp/uwsgi_temp;
                      scgi_temp_path /tmp/scgi_temp;
                      access_log syslog:server=unix:/dev/log,tag=nginx,nohostname;
                      server {
                        listen 80;
                        location /healthz {
                          return 200 "ok\n";
                        }
                      }
                    }
                  ''
              );
              containerPath = "${pkgs.nginx}/conf/nginx.conf";
              readOnly = true;
            }
            {
              hostPath = "/run/systemd/journal/dev-log";
              containerPath = "/dev/log";
              readOnly = true;
            }
          ];
        };

        web = {
          id = 10;
          dns = null;
          useNginx = true;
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
          copyToRoot = [ pkgs.util-linux ];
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
            "if unshare -U true 2>/dev/null; then exit 1; fi; touch /data/unshare-blocked; trap : TERM INT; sleep infinity & wait"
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
    machine.wait_for_unit("nginx.service")
    machine.wait_for_unit("web.service")
    machine.wait_for_unit("app.service")
    machine.wait_for_unit("dev.service")

    # 1. CAP_NET_BIND_SERVICE + bridge IP + declarative nftables DNAT (localhost)
    machine.wait_until_succeeds("curl -fsS http://10.0.1.10:80/ >/dev/null")
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8080/ >/dev/null")

    # 1b. nginx under systemd logs access logs via /dev/log without ENXIO on /dev/stdout,
    #     and restarting nginx does not tear down useNginx backend containers.
    assert machine.succeed("curl -fsS http://10.0.1.6/healthz").strip() == "ok"
    machine.wait_until_succeeds("journalctl -u nginx.service --no-pager | grep -q '/healthz'")
    web_pid = machine.succeed("systemctl show -p MainPID --value web.service").strip()
    machine.succeed("systemctl restart nginx.service")
    machine.wait_for_unit("nginx.service")
    assert machine.succeed("systemctl show -p MainPID --value web.service").strip() == web_pid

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

    # 4. /proc keeps non-PID system info (/proc/meminfo, /proc/cpuinfo) readable,
    #    hides host and other-container PIDs (ProtectProc=invisible), and mounts
    #    /proc/sys read-only (ProtectKernelTunables=true).
    machine.succeed("exec-in-container app test -r /proc/meminfo")
    machine.succeed("exec-in-container app test -r /proc/cpuinfo")
    machine.fail("exec-in-container app test -e /proc/1")
    machine.fail(f"exec-in-container app test -e /proc/{web_pid}")
    app_pid = machine.succeed("systemctl show -p MainPID --value app.service").strip()
    machine.succeed(
        f"awk '$5 == \"/proc\" && $NF ~ /(^|,)hidepid=(invisible|2)(,|$)/ {{ found=1 }} END {{ exit !found }}' /proc/{app_pid}/mountinfo"
    )
    machine.succeed(
        f"awk '$5 == \"/proc/sys\" && $6 ~ /(^|,)ro(,|$)/ {{ found=1 }} END {{ exit !found }}' /proc/{app_pid}/mountinfo"
    )

    # 4b. Capabilities, NoNewPrivs, and seccomp (RestrictNamespaces=uts) are enforced.
    #     Confirm the VM kernel allows unprivileged userns on the host so the check
    #     inside app cannot pass vacuously.
    machine.succeed("su -s /bin/sh -c 'unshare -U true' nobody")
    machine.wait_until_succeeds("test -f /var/lib/test-app-data/unshare-blocked")

    def proc_status(pid):
        out = machine.succeed(f"cat /proc/{pid}/status")
        return dict(line.split(":\t", 1) for line in out.splitlines() if ":\t" in line)

    app_status = proc_status(app_pid)
    assert app_status["CapEff"] == "0000000000000000", app_status["CapEff"]
    assert app_status["CapBnd"] == "0000000000000000", app_status["CapBnd"]
    assert app_status["NoNewPrivs"] == "1", app_status["NoNewPrivs"]
    assert app_status["Seccomp"] == "2", app_status["Seccomp"]

    web_status = proc_status(web_pid)
    assert web_status["CapEff"] == "0000000000000400", web_status["CapEff"]
    assert web_status["CapBnd"] == "0000000000000400", web_status["CapBnd"]
    assert web_status["NoNewPrivs"] == "1", web_status["NoNewPrivs"]
    assert web_status["Seccomp"] == "2", web_status["Seccomp"]

    # 5. Closure-only /nix/store isolation: host-only pkgs.hello is invisible inside app
    hello_path = machine.succeed("readlink -f $(command -v hello)").strip()
    machine.fail(f"exec-in-container app test -e {hello_path}")

    # 6. hostNixDaemon container can talk to host nix-daemon as untrusted user,
    #    sees host nix.custom.conf, and preserves sibling files in materialized buildEnv dirs
    machine.succeed("exec-in-container dev /bin/nix store ping --store daemon")
    assert machine.succeed("exec-in-container dev cat /etc/nix/nix.custom.conf").strip() == "warn-dirty = false"
    assert machine.succeed("exec-in-container dev cat /etc/nix/sibling.txt").strip() == "keep-me"
  '';
}
