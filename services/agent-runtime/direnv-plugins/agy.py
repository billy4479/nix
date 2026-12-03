import fcntl
import os
import subprocess
import sys
import tempfile
from pathlib import Path


def install_for_acp(binary, plugin, arguments):
    profile = None
    flags = iter(arguments)
    for argument in flags:
        flag, equals, value = argument.partition("=")
        if flag.lstrip("-") in {"gemini-dir", "gemini_dir"} and flag.startswith("-"):
            profile = value if equals else next(flags, None)

    if not profile:
        return

    profile = Path(profile).resolve()
    profile.mkdir(parents=True, exist_ok=True)
    # The plugin CLI has no --gemini-dir option. Set HOME for the installer
    # alone and point its .gemini at the profile used by the ACP process.
    with (profile / ".nix-direnv-plugin.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        with tempfile.TemporaryDirectory() as home:
            (Path(home) / ".gemini").symlink_to(profile, target_is_directory=True)
            env = dict(os.environ, HOME=home)
            for command in [("install", plugin), ("enable", "billy-direnv")]:
                subprocess.run(
                    [binary, "plugin", *command], env=env, stdout=sys.stderr, check=True
                )


binary, plugin, *arguments = sys.argv[1:]
if arguments[:1] == ["acp"]:
    install_for_acp(binary, plugin, arguments[1:])
os.execv(binary, [binary, *arguments])
