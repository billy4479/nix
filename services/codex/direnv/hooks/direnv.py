import json
import shlex
import sys
from pathlib import Path

# Run direnv inside the pending command, where its working directory and
# sandbox apply. Keep the original command as shell syntax for Codex's checks.
setup = shlex.quote(str(Path(__file__).with_name("load-direnv.sh")))

command = json.load(sys.stdin)["tool_input"]["command"]
json.dump(
    {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "allow",
            "updatedInput": {"command": f". {setup}\n{command}"},
        },
    },
    sys.stdout,
)
