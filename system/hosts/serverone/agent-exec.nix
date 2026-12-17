{
  config,
  lib,
  pkgs,
  ...
}:
let
  app = pkgs.agent-exec;
  runtime = "/run/agent-exec";
  t3codeUser = "container-${toString config.polpetta.containers.t3code.uid}";
  allowedContainers = lib.concatStringsSep "," config.system.build.execInContainer.allowedContainers;
  args = lib.escapeShellArgs [
    "--gate-socket"
    "/run/telegram-gate/agent-exec/gate.sock"
    "--exec-bin"
    (lib.getExe config.system.build.execInContainer)
    "--allowed-containers"
    allowedContainers
  ];
in
{
  systemd.tmpfiles.rules = [
    "d ${runtime} 0711 root root -"
  ];

  systemd.sockets.agent-exec = {
    description = "Agent container exec control socket";
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = "${runtime}/control.sock";
      SocketUser = t3codeUser;
      SocketMode = "0600";
      DirectoryMode = "0711";
    };
  };

  systemd.services.agent-exec = {
    description = "Telegram-approved container execution broker";
    requires = [
      "agent-exec.socket"
      "telegram-gate-agent-exec.socket"
    ];
    after = [
      "agent-exec.socket"
      "telegram-gate-agent-exec.socket"
    ];
    serviceConfig = {
      ExecStart = "${lib.getExe app} serve ${args}";
      Delegate = true;
      Restart = "on-failure";
      RestartSec = 5;
      PrivateTmp = true;
      ProtectHome = true;
    };
  };

  systemd.services.t3code = {
    wants = [ "agent-exec.socket" ];
    after = [ "agent-exec.socket" ];
  };
}
