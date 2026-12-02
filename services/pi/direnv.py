"""Select a native direnv whitelist only for a boundary-checked .envrc.

The manual config remains available everywhere else. A symlink must not turn
an outside .envrc into an implicitly approved one.
"""

import os
import subprocess
import sys
from pathlib import Path


def trusted(path, roots):
    path = Path(path)
    try:
        actual = path.resolve(strict=True)
    except (OSError, RuntimeError):
        return False

    def allowed(value):
        return any(value != root and value.is_relative_to(root) for root in roots)

    return allowed(path) and allowed(actual)


def config_scope(cwd, roots):
    cwd = Path(cwd).absolute()
    for parent in [cwd, *cwd.parents]:
        envrc = parent / ".envrc"
        if envrc.exists() or envrc.is_symlink():
            if trusted(parent, roots) and trusted(envrc, roots):
                return "trusted"
            return "manual"
    return "manual"


if __name__ == "__main__":
    binary, wrapper, configuration, manual, *args = sys.argv[1:]
    separator = args.index("--")
    roots = tuple(map(Path, args[:separator]))
    arguments = args[separator + 1 :]
    if arguments[:1] == ["hook"]:
        # Direnv generates hooks with its own absolute binary path.
        result = subprocess.run([binary, *arguments], stdout=subprocess.PIPE)
        sys.stdout.buffer.write(
            result.stdout.replace(os.fsencode(binary), os.fsencode(wrapper))
        )
        sys.exit(result.returncode)
    cwd = Path.cwd()
    if arguments and arguments[0] == "exec" and len(arguments) > 1:
        cwd = Path(arguments[1]).absolute()
    scope = config_scope(cwd, roots)
    if scope == "trusted" or manual == "generated":
        os.environ["DIRENV_CONFIG"] = str(Path(configuration) / scope)
    os.execv(binary, [binary, *arguments])
