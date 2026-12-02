{ pkgs }:
with pkgs;
[
  pi-coding-agent
  claude-code
  codex
  opencode
  antigravity-cli
  # Pi's Zen provider starts a local Bun relay.
  bun
]
