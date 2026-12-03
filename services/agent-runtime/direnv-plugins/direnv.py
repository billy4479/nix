import json
import shlex
import sys
from pathlib import Path


def rewrite(command):
    # Keep direnv in the tool's shell, where the working directory and sandbox
    # apply. Use a simple source command so policy can inspect the rest.
    script = shlex.quote(str(Path(__file__).absolute().with_name("load-direnv.sh")))
    prefix = f". {script}\n"
    return command if command.startswith(prefix) else prefix + command


def hook_response(provider, event):
    if provider == "claude":
        args = event["tool_input"]
        return {
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "updatedInput": {**args, "command": rewrite(args["command"])},
            }
        }

    args = event["toolCall"]["args"]
    return {
        "decision": "allow",
        "overwrite": {"CommandLine": rewrite(args["CommandLine"])},
    }


if __name__ == "__main__":
    json.dump(hook_response(sys.argv[1], json.load(sys.stdin)), sys.stdout)
