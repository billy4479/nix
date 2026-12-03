__codex_direnv_exports=$(
  log=$(mktemp) || exit $?
  trap 'rm -f -- "$log"' EXIT
  command direnv export bash 2>"$log" || {
    status=$?
    cat -- "$log" >&2
    exit "$status"
  }
) || exit $?
eval "$__codex_direnv_exports" || exit $?
unset __codex_direnv_exports
