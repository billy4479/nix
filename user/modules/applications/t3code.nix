{
  config,
  domain,
  extraConfig,
  lib,
  pkgs,
  ...
}:
let
  home = config.home.homeDirectory;
  shared = "${home}/agent-config";
  runtime = ../../../services/agent-runtime;
  tools = import (runtime + "/t3-tools.nix") { inherit pkgs; };
  skills = import (runtime + "/t3-skills.nix") {
    inherit pkgs home shared;
    machine = extraConfig.hostname;
  };
  extensions = import ../../../services/pi/extensions { inherit pkgs; };
  portable = import (runtime + "/tools.nix") { inherit pkgs; };
  desktopTools = with pkgs; [
    agent-browser
    android-tools
    bashInteractive
    chromium
    less
    nh
    nix
    openssh
  ];
  path = lib.makeBinPath ([ skills.opencode ] ++ tools ++ portable ++ desktopTools);
  piDir = lib.escapeShellArg "${skills.profile}/pi";
  claudeDir = lib.escapeShellArg "${skills.profile}/claude";
  codexDir = lib.escapeShellArg "${skills.profile}/codex";
  desktop = pkgs.symlinkJoin {
    name = "t3code-desktop-local";
    paths = [ pkgs.t3code-desktop ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = # sh
      ''
        wrapProgram "$out/bin/t3code-desktop" \
          --run ${lib.escapeShellArg "${skills.publisher} || exit $?"} \
          --run ${lib.escapeShellArg "${pkgs.python3}/bin/python3 ${../../../services/pi/setup.py} --desktop --home ${lib.escapeShellArg home} --shared ${lib.escapeShellArg shared} --extensions ${extensions} || exit $?"} \
          --prefix PATH : ${path} \
          --set PI_CODING_AGENT_DIR ${piDir} \
          --set CLAUDE_CONFIG_DIR ${claudeDir} \
          --set CODEX_HOME ${codexDir} \
          --set AGENT_BROWSER_EXECUTABLE_PATH ${lib.getExe pkgs.chromium} \
          --set AGENTUP_URL "https://agent-up.internal.${domain}" \
          --set SEARXNG_BASE_URL "https://searxng.internal.${domain}" \
          --set SEARXNG_SAFE_SEARCH 0
      '';
  };
in
{
  home.packages = [ desktop ];
  # Stable paths for T3's per-provider Binary path settings. The login shell's
  # PATH can otherwise take precedence over the desktop launcher environment.
  home.file.".local/libexec/t3code-providers".source = "${
    pkgs.symlinkJoin {
      name = "t3code-provider-bin";
      paths = [ skills.opencode ] ++ (builtins.filter (package: package != pkgs.opencode) tools);
    }
  }/bin";

  systemd.user.services.t3code-skill-sync = {
    Unit.Description = "Publish shared skills for local T3 Code harnesses";
    Service = {
      ExecStart = "${skills.publisher} --watch";
      Restart = "on-failure";
    };
    Install.WantedBy = [ "default.target" ];
  };
}
