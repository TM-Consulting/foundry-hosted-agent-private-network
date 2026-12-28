# agent

Hosted agent using the Responses protocol. It writes, reads and lists blobs with its own identity.

| File | Content |
|---|---|
| `main.py` | Tools, model tool loop, response handler |
| `Dockerfile` | Python 3.12 image, port 8088 |
| `pyproject.toml`, `uv.lock`, `uv.toml` | Locked dependencies |

| Variable | Set by | Meaning |
|---|---|---|
| `FOUNDRY_PROJECT_ENDPOINT` | Foundry | Project endpoint for model calls |
| `AZURE_AI_MODEL_DEPLOYMENT_NAME` | agent definition | Model deployment |
| `CONTAINER_URL` | agent definition | Blob container URL |
| `PYTHONNOUSERSITE` | agent definition and Dockerfile | Required for Python hosted agents |

Build: `az acr build -r <registry> -t filesagent:v1 ./agent`. The image is the same one that works on Microsoft-managed hosting.
