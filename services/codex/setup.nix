{ pkgs }:
let
  marketplace =
    pkgs.runCommand "codex-direnv-marketplace" { } # sh
      ''
        mkdir -p "$out/.agents/plugins" "$out/services/codex"
        cp ${../../.agents/plugins/marketplace.json} "$out/.agents/plugins/marketplace.json"
        cp -r ${./direnv} "$out/services/codex/direnv"
      '';
in
pkgs.writeShellScript "install-codex-direnv" # sh
  ''
    exec ${pkgs.lib.getExe pkgs.codex} plugin \
      -c 'marketplaces.billy-local.source_type="local"' \
      -c 'marketplaces.billy-local.source="${marketplace}"' \
      add direnv@billy-local
  ''
