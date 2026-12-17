---
name: exec-in-container
description: Use when you want to interact with containers on serverone.
---

Inside `t3code`, use `agent-exec` (no SSH or sudo required):

```sh
agent-exec --reason "brief explanation" <container> <command> [args...]
```

If no lease is active for `<container>`, `agent-exec` sends a Telegram approval prompt (`Approve once`, `Approve 5m`, `Approve 15m`, or `Deny`) and blocks until Billy responds. Always include a concise `--reason` explaining why you need container access.

For container logs, run `ssh serverone journalctl -u <container>.service` instead of entering the container.

These are live containers with important data on them, be very careful.
