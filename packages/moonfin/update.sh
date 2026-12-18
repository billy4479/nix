#!/usr/bin/env bash
set -euo pipefail
lib=${UPDATE_COMMON:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/update-common.sh}
source "$lib"

PKG=moonfin
cd "$(update_repo_root)"
require_cmds nix curl jq

old=$(nix_eval moonfin.version)
latest=$(gh_latest_release Moonfin-Client/Moonfin-Core)
[[ -n $latest ]] || die "failed to determine latest Moonfin release"

if [[ $old == "$latest" ]]; then
  finish "$old" "$latest"
  exit 0
fi

pkg_dir="$PWD/packages/moonfin"
nix_update -F --version="$latest" moonfin

curl -fsSL "https://raw.githubusercontent.com/Moonfin-Client/Moonfin-Core/${latest}/pubspec.lock" |
  nix run --inputs-from . nixpkgs#yq-go -- eval --output-format=json --prettyPrint >"$pkg_dir/pubspec.lock.json"

fetch_git_hashes=$(nix build --inputs-from . --no-link --print-out-paths nixpkgs#dart.fetchGitHashesScript)
"$fetch_git_hashes" --input "$pkg_dir/pubspec.lock.json" --output "$pkg_dir/git-hashes.json"

build moonfin
finish "$old" "$(nix_eval moonfin.version)"
