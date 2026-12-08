#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<EOF
Usage: $0 [--dry-run|--activate|--switch] [--notify]
Run on serverone to build the workspace HEAD.
  --activate, --switch  Authenticate with sudo upfront and activate the build.
  --dry-run             Show what Nix would build without staging a result.
  --notify              Send a Telegram notification via notify-me when done.
EOF
}

mode=""
notify=0
while (($# > 0)); do
  case "$1" in
  -h | --help)
    usage
    exit 0
    ;;
  --dry-run)
    if [[ $mode == activate ]]; then
      usage >&2
      exit 2
    fi
    mode=dry-run
    ;;
  --activate | --switch)
    if [[ $mode == dry-run ]]; then
      usage >&2
      exit 2
    fi
    mode=activate
    ;;
  --notify)
    notify=1
    ;;
  *)
    usage >&2
    exit 2
    ;;
  esac
  shift
done

if [[ $(uname -n) != serverone || $EUID == 0 ]]; then
  printf 'Run this on serverone as your normal user, not with sudo.\n' >&2
  exit 1
fi

if ((notify)) && ! command -v notify-me >/dev/null 2>&1; then
  printf 'notify-me not found in PATH.\n' >&2
  exit 1
fi

snapshot=""
sudo_keepalive_pid=""
notify_armed=0
stage="prepare"
short_rev=""

cleanup() {
  local rc=$?
  if [[ -n $sudo_keepalive_pid ]]; then
    kill "$sudo_keepalive_pid" 2>/dev/null || true
    wait "$sudo_keepalive_pid" 2>/dev/null || true
  fi
  if [[ -n $snapshot ]]; then
    rm -rf -- "$snapshot"
  fi
  if ((notify && notify_armed)); then
    local msg
    if ((rc == 0)); then
      case "$mode" in
      activate) msg="stage-serverone: activated ${short_rev}" ;;
      dry-run) msg="stage-serverone: dry-run succeeded for ${short_rev}" ;;
      *) msg="stage-serverone: built ${short_rev}" ;;
      esac
    else
      msg="stage-serverone: failed during ${stage} for ${short_rev:-unknown} (exit ${rc})"
    fi
    notify-me "$msg" || printf 'Warning: notify-me failed.\n' >&2
  fi
}
trap cleanup EXIT

if [[ $mode == activate ]]; then
  sudo -v
  (
    sleep_pid=""
    trap 'kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT
    while kill -0 "$$" 2>/dev/null; do
      sleep 60 &
      sleep_pid=$!
      wait "$sleep_pid" 2>/dev/null || true
      sudo -n -v 2>/dev/null || exit 0
    done
  ) </dev/null >/dev/null 2>&1 &
  sudo_keepalive_pid=$!
fi

notify_armed=1

repo=/mnt/SSD/apps/workspaces/nix
# The shared checkout belongs to the workspace container user.
workspace_git=(git -c "safe.directory=$repo" -C "$repo")
rev=$("${workspace_git[@]}" rev-parse --verify HEAD)
short_rev=${rev:0:8}
if [[ -n $("${workspace_git[@]}" status --porcelain) ]]; then
  printf 'Warning: only committed files from HEAD are included.\n' >&2
fi
printf 'Building workspace commit %s on serverone\n' "$rev" >&2

umask 077
snapshot=$(mktemp -d)
"${workspace_git[@]}" archive --format=tar "$rev" | tar -xf - -C "$snapshot"

flake="path:$snapshot#nixosConfigurations.serverone.config.system.build.toplevel"
stage="build"
if [[ $mode == dry-run ]]; then
  nix build --no-update-lock-file --no-link --dry-run "$flake"
else
  state="$HOME/.local/state/serverone-deploy"
  mkdir -p "$state"
  result=$(nix build --no-update-lock-file --out-link "$state/result" --print-out-paths "$flake")
  if [[ $mode == activate ]]; then
    stage="activate"
    activate-system "$result"
  else
    printf '\nTo activate this build (requires sudo):\n  activate-system %s\n' "$result"
  fi
fi
