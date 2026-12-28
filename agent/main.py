"""Network probe hosted agent: DNS, TCP and HTTP from inside the injected subnet. No model involved."""
import asyncio
import json
import os
import socket
import urllib.request
from urllib.parse import urlparse

from azure.ai.agentserver.responses import (
    CreateResponse, ResponseContext, ResponsesAgentServerHost, ResponsesServerOptions, TextResponse,
)

TARGETS = [t for t in os.environ.get("TARGETS", "").split(",") if t]


def _probe(url: str) -> dict:
    u = urlparse(url)
    port = u.port or (443 if u.scheme == "https" else 80)
    out = {"url": url}
    try:
        out["dns"] = sorted({a[4][0] for a in socket.getaddrinfo(u.hostname, port, socket.AF_INET)})
        with socket.create_connection((u.hostname, port), timeout=5) as s:
            out["tcp"] = "ok"
            out["source_ip"] = s.getsockname()[0]
        with urllib.request.urlopen(url, timeout=10) as r:
            out["http"] = r.status
            out["body"] = r.read(200).decode("utf-8", "replace")
    except Exception as exc:  # reported to the caller: this is the test result
        out["error"] = f"{type(exc).__name__}: {exc}"
    return out


app = ResponsesAgentServerHost(options=ResponsesServerOptions())


@app.response_handler
async def handler(request: CreateResponse, context: ResponseContext, _cancel: asyncio.Event):
    loop = asyncio.get_running_loop()
    results = [await loop.run_in_executor(None, _probe, t) for t in TARGETS]
    return TextResponse(context, request, text=json.dumps(results, indent=1))


app.run()
