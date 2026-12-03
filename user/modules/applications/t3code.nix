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
  installCodexDirenv = import ../../../services/codex/setup.nix { inherit pkgs; };
  direnvPlugins = import (runtime + "/direnv-plugins.nix") { inherit pkgs; };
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
  path = lib.makeBinPath (
    [
      skills.opencode
      config.programs.direnv.package
    ]
    ++ tools
    ++ portable
    ++ desktopTools
  );
  wrapperArgs = lib.escapeShellArgs [
    "--run"
    "${skills.publisher} || exit $?"
    "--run"
    "${pkgs.python3}/bin/python3 ${../../../services/pi/setup.py} --desktop --home ${lib.escapeShellArg home} --shared ${lib.escapeShellArg shared} --extensions ${extensions} || exit $?"
    "--run"
    "CODEX_HOME=${lib.escapeShellArg "${skills.profile}/codex"} ${installCodexDirenv} || exit $?"
    "--run"
    "HOME=${lib.escapeShellArg "${skills.profile}/antigravity"} ${direnvPlugins.installAntigravity} || exit $?"
    "--prefix"
    "PATH"
    ":"
    path
    "--set"
    "PI_CODING_AGENT_DIR"
    "${skills.profile}/pi"
    "--set"
    "CLAUDE_CONFIG_DIR"
    "${skills.profile}/claude"
    "--set"
    "CODEX_HOME"
    "${skills.profile}/codex"
    "--set"
    "AGENT_BROWSER_EXECUTABLE_PATH"
    (lib.getExe pkgs.chromium)
    "--set"
    "AGENTUP_URL"
    "https://agent-up.internal.${domain}"
    "--set"
    "SEARXNG_BASE_URL"
    "https://searxng.internal.${domain}"
    "--set"
    "SEARXNG_SAFE_SEARCH"
    "0"
  ];
  desktop = pkgs.symlinkJoin {
    name = "t3code-desktop-local";
    paths = [ pkgs.t3code-desktop ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = # sh
      ''
        wrapProgram "$out/bin/t3code-desktop" ${wrapperArgs}
      '';
  };
in
{
  home.packages = [ desktop ];
  programs.direnv.package = import ../../../services/pi/direnv.nix {
    inherit pkgs;
    roots = [ "${home}/.t3/worktrees" ];
    preserveManualConfig = true;
  };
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
