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

token=$(curl -fsSL "https://ghcr.io/token?service=ghcr.io&scope=repository:toeverything/affine:pull" | jq -r .token)
[[ -n $token ]] || die "failed to obtain GHCR pull token"

new_digest=$(
  curl -fsSL \
    -H "Authorization: Bearer $token" \
    -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json" \
    "https://ghcr.io/v2/toeverything/affine/manifests/$new" |
    jq -r '.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64") | .digest' |
    head -n1
)
[[ -n $new_digest ]] || die "failed to resolve linux/amd64 image digest for ghcr.io/toeverything/affine:$new"

old_digest=$(nix_eval affine-server.imageDigest)

if [[ $old != "$new" ]]; then
  sed_replace packages/affine-server/default.nix "version = \"$old\";" "version = \"$new\";"
fi
if [[ $old_digest != "$new_digest" ]]; then
  sed_replace packages/affine-server/default.nix "imageDigest = \"$old_digest\";" "imageDigest = \"$new_digest\";"
fi

if [[ $old != "$new" || $old_digest != "$new_digest" ]]; then
  rehash_fod affine-server.src packages/affine-server/default.nix
fi
build affine-server
finish "$old" "$new"
