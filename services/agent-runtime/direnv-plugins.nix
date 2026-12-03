{ pkgs }:
let
  mkPlugin =
    provider: hooks:
    pkgs.runCommand "t3-${provider}-direnv" { } # sh
      ''
        mkdir -p "$out"
        cp -r --no-preserve=mode ${./direnv-plugins + "/${provider}"}/. "$out/"
        cp ${./direnv-plugins/direnv.py} "$out/direnv.py"
        cp ${../codex/direnv/hooks/load-direnv.sh} "$out/load-direnv.sh"
        substituteInPlace "$out/${hooks}" --replace-fail 'python3 ' '${pkgs.lib.getExe pkgs.python3} '
      '';
  claudePlugin = mkPlugin "claude" "hooks/hooks.json";
  antigravityPlugin = mkPlugin "antigravity" "hooks.json";
in
{
  claude =
    pkgs.writeShellScriptBin "claude" # sh
      ''
        exec ${pkgs.lib.getExe pkgs.claude-code} --plugin-dir ${claudePlugin} "$@"
      '';
  installAntigravity =
    pkgs.writeShellScript "install-antigravity-direnv" # sh
      ''
        ${pkgs.lib.getExe' pkgs.antigravity-cli "agy"} plugin install ${antigravityPlugin} || exit $?
        exec ${pkgs.lib.getExe' pkgs.antigravity-cli "agy"} plugin enable billy-direnv
      '';
}
