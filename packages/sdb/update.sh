#!/usr/bin/env bash
# Update sdb: latest ubuntu-64 release from Samsung's official Tizen Studio
# package index.
set -euo pipefail
lib=${UPDATE_COMMON:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/update-common.sh}
source "$lib"

PKG=sdb
cd "$(update_repo_root)"
require_cmds curl awk nix

file=packages/sdb/default.nix
old=$(nix_eval sdb.version)
new=$(
  curl -fsSL "https://download.tizen.org/sdk/tizenstudio/official/pkg_list_ubuntu-64" |
    tr -d '\r' |
    awk '
      /^Package : / { in_sdb = ($3 == "sdb") }
      in_sdb && /^Version : / { version = $3; in_sdb = 0 }
      END { print version }
    '
)
[[ -n $new ]] || die "could not fetch the latest sdb version"

if [[ $old != "$new" ]]; then
  info "updating $old -> $new"
  sed_replace "$file" "version = \"$old\"" "version = \"$new\""
  rehash_fod sdb.src "$file"
fi

build sdb
finish "$old" "$(nix_eval sdb.version)"
