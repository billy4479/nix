{ pkgs }:
with pkgs;
[
  pi-coding-agent
  (import ./direnv-plugins.nix { inherit pkgs; }).claude
  codex
  opencode
  (import ./direnv-plugins.nix { inherit pkgs; }).antigravity
  # Pi's Zen provider starts a local Bun relay.
  bun
]
