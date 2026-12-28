# scripts

Run from the repository root with `az login` done. `RG` overrides the resource group (default `rg-agent-aks-lab`).

| Script | What it does |
|---|---|
| `env.sh` | Sourced by the others: finds resource names, gets a token, defines `ask` |
| `deploy.sh` | Builds the image, creates `files-agent`, grants it the container, waits for `active` |
| `test.sh` | Write, read and list through the agent, then shows the agent pods |
| `monitor.sh [since]` | Requests in `foundry-router`, agent pods and their logs, for example `scripts/monitor.sh 1h` |
| `stop-sessions.sh` | Stops running agent sessions to free the node; nothing is deleted |
| `verify.sh` | Regenerates `verification/*.txt` with IDs and IP redacted |

`monitor.sh`, `test.sh` and `verify.sh` use `az aks command invoke`, so `kubectl` is not needed on your machine.
