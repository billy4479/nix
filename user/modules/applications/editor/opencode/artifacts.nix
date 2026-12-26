{
  pkgs,
  domain,
}:
let
  package = pkgs.symlinkJoin {
    name = "opencode";
    paths = [ pkgs.opencode ];
    nativeBuildInputs = [ pkgs.makeWrapper ];

    postBuild =
      let
        path = pkgs.lib.makeBinPath (
          import ../../../../../services/agent-runtime/tools.nix {
            inherit pkgs;
          }
        );
      in
      # sh
      ''
        # nixpkgs' opencode 2.x also ships an `opencode2` alias; remove it so
        # nothing can run the binary without the wrapper's PATH and env.
        rm -f "$out/bin/opencode2"

        wrapProgram "$out/bin/opencode" \
          --prefix PATH : ${path} \
          --set AGENTUP_URL "https://agent-up.${domain}" \
          --set BYPARR_URL "https://byparr.${domain}" \
          --set SEARXNG_BASE_URL "https://searxng.${domain}" \
          --set SEARXNG_SAFE_SEARCH 0
      '';
  };

in
{
  inherit package;
  config = ./config;
}
