{
  config,
  lib,
  pkgs,
  ...
}:
let
  app = pkgs.telegram-gate;
  runtime = "/run/telegram-gate";
  waReaderUser = "container-${toString config.polpetta.containers.wa-reader.uid}";
in
{
  sops.secrets = {
    telegram-bot-token.restartUnits = [ "telegram-gate.service" ];
    telegram-bot-chat-id.restartUnits = [ "telegram-gate.service" ];
  };

  systemd.tmpfiles.rules = [
    "d ${runtime} 0711 root root -"
    "d ${runtime}/wa-reader 0711 root root -"
    "d ${runtime}/agent-exec 0700 root root -"
  ];

  systemd.sockets.telegram-gate-wa-reader = {
    description = "Telegram gate socket for wa-reader";
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = "${runtime}/wa-reader/gate.sock";
      SocketUser = waReaderUser;
      SocketGroup = "containers";
      SocketMode = "0600";
      DirectoryMode = "0711";
      FileDescriptorName = "wa-reader";
      Service = "telegram-gate.service";
    };
  };

  systemd.sockets.telegram-gate-agent-exec = {
    description = "Telegram gate socket for agent-exec";
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = "${runtime}/agent-exec/gate.sock";
      SocketUser = "root";
      SocketMode = "0600";
      DirectoryMode = "0700";
      FileDescriptorName = "agent-exec";
      Service = "telegram-gate.service";
    };
  };

  systemd.services.telegram-gate = {
    description = "Shared Telegram inline-keyboard approval broker";
    wantedBy = [ "multi-user.target" ];
    requires = [
      "telegram-gate-wa-reader.socket"
      "telegram-gate-agent-exec.socket"
    ];
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "telegram-gate-wa-reader.socket"
      "telegram-gate-agent-exec.socket"
    ];
    serviceConfig = {
      DynamicUser = true;
      LoadCredential = [
        "telegram-bot-token:${config.sops.secrets.telegram-bot-token.path}"
        "telegram-bot-chat-id:${config.sops.secrets.telegram-bot-chat-id.path}"
      ];
      ExecStart = lib.getExe app;
      Restart = "always";
      RestartSec = 5;
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      LockPersonality = true;
      RestrictNamespaces = true;
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
        "AF_INET6"
      ];
    };
  };

  systemd.services.wa-reader = {
    wants = [ "telegram-gate-wa-reader.socket" ];
    after = [ "telegram-gate-wa-reader.socket" ];
  };
}
