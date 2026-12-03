__codex_direnv_exports=$(command direnv export bash) || exit $?
eval "$__codex_direnv_exports" || exit $?
unset __codex_direnv_exports
