#!/usr/bin/env bash
set -euo pipefail
lib=${UPDATE_COMMON:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/update-common.sh}
source "$lib"

PKG=affine-server
cd "$(update_repo_root)"
require_cmds nix curl jq

old=$(nix_eval affine-server.version)
tag=$(gh_latest_release toeverything/AFFiNE)
[[ -n $tag ]] || die "failed to fetch latest release from toeverything/AFFiNE"
new=${tag#v}

if [[ $old != "$new" ]]; then
  sed_replace packages/affine-server/default.nix "version = \"$old\";" "version = \"$new\";"
  rehash_fod affine-server.src packages/affine-server/default.nix
fi

rehash_fod affine-server.cargoDeps packages/affine-server/default.nix
rehash_fod affine-server.yarnOfflineCache packages/affine-server/default.nix
build affine-server
finish "$old" "$new"
