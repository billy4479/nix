#!/usr/bin/env bash
set -euo pipefail
lib=${UPDATE_COMMON:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/update-common.sh}
source "$lib"

PKG=flectar-mail
cd "$(update_repo_root)"
require_cmds nix

old=$(nix_eval flectar-mail.version)
nix_update -F --use-github-releases flectar-mail
build flectar-mail
finish "$old" "$(nix_eval flectar-mail.version)"
