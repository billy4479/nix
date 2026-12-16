{
  pkgs,
  home,
  machine,
  shared,
}:
let
  profile = "${home}/.t3/profiles";
  browser = "${pkgs.agent-browser}/skills/agent-browser";
in
{
  inherit profile;
  publisher = pkgs.writeShellScript "t3-skill-sync" ''
    exec ${pkgs.python3}/bin/python3 ${./t3-skills.py} \
      --home ${pkgs.lib.escapeShellArg home} --profile ${pkgs.lib.escapeShellArg profile} \
      --shared ${pkgs.lib.escapeShellArg shared} --machine ${pkgs.lib.escapeShellArg machine} \
      --browser ${browser} "$@"
  '';
  opencode = pkgs.writeShellScriptBin "opencode" ''
    # OpenCode imports Claude and shared .agents skills from its user home.
    # It must not see the Claude or standalone OpenCode profile.
    export HOME=${pkgs.lib.escapeShellArg "${profile}/opencode"}
    export XDG_CONFIG_HOME="$HOME/config" XDG_DATA_HOME="$HOME/data"
    export XDG_CACHE_HOME="$HOME/cache" XDG_STATE_HOME="$HOME/state"
    unset CLAUDE_CONFIG_DIR
    export GIT_CONFIG_GLOBAL="''${GIT_CONFIG_GLOBAL:-${home}/.gitconfig}"
    exec ${pkgs.lib.getExe pkgs.opencode} "$@"
  '';
}
